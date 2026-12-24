// TLB: remembers the last 16 translations so we do not walk the page table
// every time. Fully associative: a page can sit in any slot, so a lookup
// compares against all 16 slots at once.

module tlb (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush,        // SFENCE.VMA: forget everything

    // lookup (combinational)
    input  logic [19:0] lookup_vpn,   // va[31:12]
    input  logic [8:0]  lookup_asid,
    output logic        hit,
    output logic [31:0] hit_pte,
    output logic        hit_super,    // 1 = 4 MB page, 0 = 4 KB page

    // fill (written on the clock edge)
    input  logic        fill_valid,
    input  logic [19:0] fill_vpn,
    input  logic [8:0]  fill_asid,
    input  logic [31:0] fill_pte,
    input  logic        fill_super
);

    // shortcut: the whole PTE is stored, V and RSW bits included, because it is
    // easy to read. Drop those 3 bits per slot if area matters.
    logic        valid    [16];
    logic [19:0] vpn      [16];
    logic [8:0]  asid     [16];
    logic [31:0] pte      [16];
    logic        is_super [16];

    logic [3:0]  next_slot;           // round-robin: the slot to overwrite next

    logic [15:0] match;

    always_comb begin
        for (int i = 0; i < 16; i++) begin
            // A 4 MB page covers all 1024 values of vpn[9:0], so ignore them.
            // A global page (pte bit 5) belongs to every address space, so
            // ignore the ASID.
            match[i] = valid[i]
                    && (vpn[i][19:10] == lookup_vpn[19:10])
                    && (is_super[i] || vpn[i][9:0] == lookup_vpn[9:0])
                    && (pte[i][5]   || asid[i]     == lookup_asid);
        end
    end

    always_comb begin
        hit       = |match;
        hit_pte   = '0;
        hit_super = 1'b0;
        // If software breaks the rules and two slots match, the last one wins.
        // We must never mix bits of two entries.
        for (int i = 0; i < 16; i++) begin
            if (match[i]) begin
                hit_pte   = pte[i];
                hit_super = is_super[i];
            end
        end
    end

    // Only valid and next_slot need a reset. The other fields are not looked at
    // until valid is 1.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            next_slot <= '0;
            for (int i = 0; i < 16; i++) valid[i] <= 1'b0;
        end else if (flush) begin
            // flush is tested before fill, so it wins if both come together
            next_slot <= '0;
            for (int i = 0; i < 16; i++) valid[i] <= 1'b0;
        end else if (fill_valid) begin
            valid[next_slot] <= 1'b1;
            next_slot        <= next_slot + 4'd1;   // 15 + 1 wraps to 0
        end
    end

    always_ff @(posedge clk) begin
        if (fill_valid) begin
            vpn[next_slot]      <= fill_vpn;
            asid[next_slot]     <= fill_asid;
            pte[next_slot]      <= fill_pte;
            is_super[next_slot] <= fill_super;
        end
    end

endmodule
