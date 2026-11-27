// SPDX-License-Identifier: CERN-OHL-S-2.0
// Convolution accelerator demo: the same 3x3 convolution is run in C on the
// CPU and on the accelerator, and the two results are compared byte by byte.
// Function and register map: docs/CONV_ACCEL_SPEC.md.
#include <stdint.h>

#define IMG_W             64u
#define IMG_H             32u
#define IMG_BYTES         (IMG_W * IMG_H)

// Uncached RAM window shared with the accelerator and the DMA.
#define CONV_SRC_ADDR     0x000C0000u
#define CONV_DST_ADDR     0x000C0800u
#define GUARD_ADDR        0x000C1000u
#define DMA_SRC_ADDR      0x000C1400u
#define DMA_DST_ADDR      0x000C1800u
#define RESULT_ADDR       0x000C1F00u
#define IRQ_CONV_COUNT    0x000C1F10u
#define IRQ_DMA_COUNT     0x000C1F14u
#define IRQ_LAST_CAUSE    0x000C1F18u
#define PERF_CYCLES0      0x000C1F30u
#define PERF_CYCLES1      0x000C1F34u
#define GUARD_VALUE       0xC0DE2003u
#define DMA_WORDS         256u    // long enough to overlap the accelerator job

#define GPIO_OUT          0x00100000u
#define UART_CTRL         0x00100008u
#define UART_CLKDIV       0x0010000Cu
#define UART_TX           0x00100010u

#define DMA_BASE          0x00100040u
#define DMA_SRC           (DMA_BASE + 0x00u)
#define DMA_DST           (DMA_BASE + 0x04u)
#define DMA_LEN_BYTES     (DMA_BASE + 0x08u)
#define DMA_CTRL          (DMA_BASE + 0x0Cu)
#define DMA_STATUS        (DMA_BASE + 0x10u)

#define CONV_BASE         0x001000C0u
#define CONV_CTRL         (CONV_BASE + 0x00u)
#define CONV_STATUS       (CONV_BASE + 0x04u)
#define CONV_SRC          (CONV_BASE + 0x08u)
#define CONV_DST          (CONV_BASE + 0x0Cu)
#define CONV_DIM          (CONV_BASE + 0x10u)
#define CONV_KERNEL0      (CONV_BASE + 0x14u)
#define CONV_KERNEL1      (CONV_BASE + 0x18u)
#define CONV_KERNEL2      (CONV_BASE + 0x1Cu)
#define CONV_BIAS         (CONV_BASE + 0x20u)
#define CONV_CYCLES       (CONV_BASE + 0x24u)

#define ST_BUSY           (1u << 0)
#define ST_DONE           (1u << 1)
#define ST_ERROR          (1u << 2)
#define ST_IRQ_PENDING    (1u << 3)
#define CTRL_START        (1u << 0)
#define CTRL_IRQ_EN       (1u << 1)
#define CTRL_RELU_EN      (1u << 2)

#define RESULT_PASS       0x600D600Du
#define RESULT_FAIL_BASE  0xBAD00000u
#define POLL_LIMIT        200000u

// Kernel and the two jobs; scripts/conv_model.py holds the same constants.
static const int8_t kernel[9] = {-3, 5, -7, 11, 23, -13, 6, -9, 4};

// Ordinary cached RAM: the software version works on these.
static int8_t image[IMG_BYTES];
static int8_t sw_out[IMG_BYTES];

static inline void write32(uint32_t addr, uint32_t value) {
    *(volatile uint32_t *)(uintptr_t)addr = value;
}

static inline uint32_t read32(uint32_t addr) {
    return *(volatile uint32_t *)(uintptr_t)addr;
}

static void uart_puts(const char *text) {
    while (*text != '\0') {
        write32(UART_TX, (uint32_t)(uint8_t)*text);
        ++text;
    }
}

__attribute__((noreturn)) static void halt(void) {
    for (;;) __asm__ volatile ("nop");
}

__attribute__((noreturn)) static void fail(uint32_t reason) {
    write32(RESULT_ADDR, RESULT_FAIL_BASE | reason);
    uart_puts("P2_CONV_FAIL\n");
    halt();
}

static int8_t conv_pattern(uint32_t i) {
    return (int8_t)(uint8_t)((i * 37u + (i >> 5) * 11u + 5u) ^ (i >> 3));
}

static uint32_t dma_pattern(uint32_t index) {
    return 0xC0010000u ^ (index * 0x01020305u);
}

// Reference implementation of section 2 of the specification.
static void conv3x3_sw(const int8_t *in, int8_t *out, uint32_t width, uint32_t height,
                       const int8_t *k, int32_t bias, uint32_t shift, int relu) {
    for (uint32_t y = 0; y < height; ++y) {
        for (uint32_t x = 0; x < width; ++x) {
            int32_t acc = bias;
            for (uint32_t i = 0; i < 3u; ++i) {
                const uint32_t yy = y + i - 1u;          // wraps below row 0
                if (yy >= height) continue;
                for (uint32_t j = 0; j < 3u; ++j) {
                    const uint32_t xx = x + j - 1u;
                    if (xx >= width) continue;
                    acc += (int32_t)k[3u * i + j] * (int32_t)in[yy * width + xx];
                }
            }
            if (shift != 0u) acc = (acc + (1 << (shift - 1u))) >> shift;
            if (acc > 127) acc = 127;
            if (acc < -128) acc = -128;
            if (relu && acc < 0) acc = 0;
            out[y * width + x] = (int8_t)acc;
        }
    }
}

#ifdef P2_INTERRUPT_DEMO
void __attribute__((interrupt("machine"), aligned(4))) p2_interrupt(void) {
    uint32_t cause;
    __asm__ volatile ("csrr %0, mcause" : "=r"(cause));
    write32(IRQ_LAST_CAUSE, cause);
    if (cause != 0x8000000Bu) fail(11u);
    if ((read32(CONV_STATUS) & ST_IRQ_PENDING) != 0u) {
        write32(CONV_STATUS, ST_IRQ_PENDING);
        if ((read32(CONV_STATUS) & ST_IRQ_PENDING) != 0u) fail(12u);
        write32(IRQ_CONV_COUNT, read32(IRQ_CONV_COUNT) + 1u);
    }
    if ((read32(DMA_STATUS) & ST_IRQ_PENDING) != 0u) {
        write32(DMA_STATUS, ST_IRQ_PENDING);
        if ((read32(DMA_STATUS) & ST_IRQ_PENDING) != 0u) fail(13u);
        write32(IRQ_DMA_COUNT, read32(IRQ_DMA_COUNT) + 1u);
    }
}

static void enable_interrupts(void) {
    write32(IRQ_CONV_COUNT, 0u);
    write32(IRQ_DMA_COUNT, 0u);
    write32(IRQ_LAST_CAUSE, 0u);
    const uintptr_t vector = (uintptr_t)&p2_interrupt;
    const uint32_t external = 1u << 11;
    __asm__ volatile ("csrw mtvec, %0" :: "r"(vector) : "memory");
    __asm__ volatile ("csrw mie, %0" :: "r"(external) : "memory");
    __asm__ volatile ("csrsi mstatus, 8" ::: "memory");
}
#define IRQ_BITS CTRL_IRQ_EN
#else
#define IRQ_BITS 0u
#endif

// Program and run one accelerator job, then wait for it.
static void conv_hw(int32_t bias, uint32_t shift, int relu, uint32_t irq_count_after) {
    write32(CONV_STATUS, 0x1Eu);
    write32(CONV_SRC, CONV_SRC_ADDR);
    write32(CONV_DST, CONV_DST_ADDR);
    write32(CONV_DIM, (IMG_H << 8) | IMG_W);
    write32(CONV_KERNEL0, (uint32_t)(uint8_t)kernel[0] | ((uint32_t)(uint8_t)kernel[1] << 8) |
                          ((uint32_t)(uint8_t)kernel[2] << 16) | ((uint32_t)(uint8_t)kernel[3] << 24));
    write32(CONV_KERNEL1, (uint32_t)(uint8_t)kernel[4] | ((uint32_t)(uint8_t)kernel[5] << 8) |
                          ((uint32_t)(uint8_t)kernel[6] << 16) | ((uint32_t)(uint8_t)kernel[7] << 24));
    write32(CONV_KERNEL2, (uint32_t)(uint8_t)kernel[8] | (shift << 16));
    write32(CONV_BIAS, (uint32_t)bias & 0xFFFFu);
    write32(CONV_CTRL, CTRL_START | IRQ_BITS | (relu ? CTRL_RELU_EN : 0u));
#ifdef P2_INTERRUPT_DEMO
    for (uint32_t poll = 0; poll < POLL_LIMIT; ++poll) {
        if (read32(IRQ_CONV_COUNT) == irq_count_after) break;
        if (poll == POLL_LIMIT - 1u) fail(20u);
    }
    if ((read32(CONV_STATUS) & (ST_BUSY | ST_DONE | ST_ERROR)) != ST_DONE) fail(21u);
#else
    (void)irq_count_after;
    uint32_t status = 0;
    for (uint32_t poll = 0; poll < POLL_LIMIT; ++poll) {
        status = read32(CONV_STATUS);
        if ((status & ST_ERROR) != 0u) fail(22u);
        if ((status & ST_DONE) != 0u) break;
    }
    if ((status & (ST_BUSY | ST_DONE)) != ST_DONE) fail(23u);
#endif
}

static void compare(uint32_t reason) {
    const volatile uint8_t *const hw = (const volatile uint8_t *)(uintptr_t)CONV_DST_ADDR;
    for (uint32_t i = 0; i < IMG_BYTES; ++i) {
        if (hw[i] != (uint8_t)sw_out[i]) fail(reason);
    }
}

int main(void) {
    volatile uint8_t *const src = (volatile uint8_t *)(uintptr_t)CONV_SRC_ADDR;
    volatile uint32_t *const dma_src = (volatile uint32_t *)(uintptr_t)DMA_SRC_ADDR;
    volatile uint32_t *const dma_dst = (volatile uint32_t *)(uintptr_t)DMA_DST_ADDR;

    write32(UART_CTRL, 0u);
    write32(UART_CLKDIV, 4u);
    write32(UART_CTRL, 1u);
    write32(RESULT_ADDR, 0u);
    write32(GPIO_OUT, 0u);
#ifdef P2_INTERRUPT_DEMO
    enable_interrupts();
#endif

    for (uint32_t i = 0; i < IMG_BYTES; ++i) {
        image[i] = conv_pattern(i);
        src[i] = (uint8_t)image[i];
    }
    write32(GUARD_ADDR, GUARD_VALUE);
    for (uint32_t i = 0; i < DMA_WORDS; ++i) {
        dma_src[i] = dma_pattern(i);
        dma_dst[i] = 0u;
    }
    write32(DMA_STATUS, 0x1Eu);
    write32(DMA_SRC, DMA_SRC_ADDR);
    write32(DMA_DST, DMA_DST_ADDR);
    write32(DMA_LEN_BYTES, DMA_WORDS * sizeof(uint32_t));

    // Job 0. The testbench counts clocks between these GPIO values:
    // 1..2 software, 2..3 accelerator including its register programming.
    write32(GPIO_OUT, 1u);
    conv3x3_sw(image, sw_out, IMG_W, IMG_H, kernel, -300, 4u, 0);
    write32(DMA_CTRL, CTRL_START | IRQ_BITS);   // a DMA copy competes for the RAM port
    write32(GPIO_OUT, 2u);
    conv_hw(-300, 4u, 0, 1u);
    write32(GPIO_OUT, 3u);
    write32(PERF_CYCLES0, read32(CONV_CYCLES));
    compare(30u);

    for (uint32_t poll = 0; poll < POLL_LIMIT; ++poll) {
        if ((read32(DMA_STATUS) & ST_BUSY) == 0u) break;
        if (poll == POLL_LIMIT - 1u) fail(31u);
    }
    if ((read32(DMA_STATUS) & (ST_DONE | ST_ERROR)) != ST_DONE) fail(32u);
#ifdef P2_INTERRUPT_DEMO
    for (uint32_t poll = 0; poll < POLL_LIMIT; ++poll) {
        if (read32(IRQ_DMA_COUNT) == 1u) break;
        if (poll == POLL_LIMIT - 1u) fail(33u);
    }
#endif
    for (uint32_t i = 0; i < DMA_WORDS; ++i) {
        if (dma_dst[i] != dma_pattern(i)) fail(34u);
    }

    // Job 1: different scaling, ReLU on, output saturates.
    conv3x3_sw(image, sw_out, IMG_W, IMG_H, kernel, 1000, 2u, 1);
    conv_hw(1000, 2u, 1, 2u);
    write32(GPIO_OUT, 4u);
    write32(PERF_CYCLES1, read32(CONV_CYCLES));
    compare(35u);

    if (read32(GUARD_ADDR) != GUARD_VALUE) fail(36u);
    for (uint32_t i = 0; i < IMG_BYTES; ++i) {
        if (src[i] != (uint8_t)image[i]) fail(37u);
    }
#ifdef P2_INTERRUPT_DEMO
    if (read32(IRQ_CONV_COUNT) != 2u || read32(IRQ_LAST_CAUSE) != 0x8000000Bu) fail(38u);
#endif

    uart_puts("P2_CONV_PASS\n");
    write32(RESULT_ADDR, RESULT_PASS);
    halt();
}
