// Byte-addressed sparse memory shared by the bus responder in tb_top (front
// door) and by sequences and the scoreboard (back door). Static, so no handle
// has to be passed between the module world and the class world.
class conv_ram;
    static bit [7:0] mem [bit [31:0]];

    static function bit [7:0] get(bit [31:0] addr);
        return mem.exists(addr) ? mem[addr] : 8'h00;
    endfunction

    static function void set(bit [31:0] addr, bit [7:0] value);
        mem[addr] = value;
    endfunction

    static function bit [127:0] read_beat(bit [31:0] addr);
        bit [127:0] data;
        for (int i = 0; i < 16; i++) data[i*8 +: 8] = get(addr + i);
        return data;
    endfunction

    static function void write_beat(bit [31:0] addr, bit [127:0] data);
        for (int i = 0; i < 16; i++) set(addr + i, data[i*8 +: 8]);
    endfunction
endclass
