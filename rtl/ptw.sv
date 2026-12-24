// Page-table walker. Reads one or two PTEs from memory over an AXI read
// channel and returns the leaf PTE, or a fault.
//
// Sv32 PTE:  31..10  9..8  7 6 5 4 3 2 1 0
//             PPN    RSW   D A G U X W R V
//
// Permission checks (U, SUM, MXR, A, D on the leaf) are not done here. They
// depend on who is asking, so mmu.sv does them for both TLB hits and walks.

module ptw (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        start,         // 1-cycle pulse
    input  logic [19:0] vpn,           // must stay stable until done
    input  logic [21:0] root_ppn,      // satp.PPN

    output logic        done,          // 1-cycle pulse, outputs below are valid
    output logic [31:0] leaf_pte,
    output logic        leaf_super,
    output logic        page_fault,
    output logic        access_fault,

    // AXI4-Lite style read channel
    output logic        arvalid,
    input  logic        arready,
    output logic [33:0] araddr,
    input  logic        rvalid,
    output logic        rready,
    input  logic [31:0] rdata,
    input  logic [1:0]  rresp
);

    typedef enum logic [1:0] {IDLE, SEND_ADDR, WAIT_DATA, FINISH} state_t;
    state_t state;

    logic level;        // 1 = first-level table, 0 = second-level table
    logic ptr_global;   // G bit of the first-level pointer

    // Names for the bits of the PTE that is arriving
    logic v, r, w, x;
    assign {x, w, r, v} = rdata[3:0];

    // AXI rule: once arvalid is 1, it and araddr must not change until arready.
    // arvalid depends only on the state and araddr is a register, so this holds.
    assign arvalid = (state == SEND_ADDR);
    assign rready  = (state == WAIT_DATA);
    assign done    = (state == FINISH);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= IDLE;
            level        <= 1'b1;
            ptr_global   <= 1'b0;
            araddr       <= '0;
            leaf_pte     <= '0;
            leaf_super   <= 1'b0;
            page_fault   <= 1'b0;
            access_fault <= 1'b0;
        end else begin
            case (state)
                IDLE: if (start) begin
                    // Table base (4 KB aligned) + index * 4 bytes.
                    // 22 + 10 + 2 = 34 bits.
                    araddr       <= {root_ppn, vpn[19:10], 2'b00};
                    level        <= 1'b1;
                    ptr_global   <= 1'b0;
                    page_fault   <= 1'b0;
                    access_fault <= 1'b0;
                    state        <= SEND_ADDR;
                end

                SEND_ADDR: if (arready) state <= WAIT_DATA;

                WAIT_DATA: if (rvalid) begin
                    state <= FINISH;    // the pointer case below overrides this

                    if (rresp != 2'b00) begin
                        // The bus failed, so rdata means nothing.
                        // This check has to come first.
                        access_fault <= 1'b1;
                    end else if (!v || (!r && w)) begin
                        // invalid, or the reserved "write without read" encoding
                        page_fault <= 1'b1;
                    end else if (!r && !x) begin
                        // Pointer to the next table. There is no third level,
                        // and D, A, U (bits 7, 6, 4) are reserved in a pointer.
                        if (!level || rdata[7] || rdata[6] || rdata[4]) begin
                            page_fault <= 1'b1;
                        end else begin
                            araddr     <= {rdata[31:10], vpn[9:0], 2'b00};
                            level      <= 1'b0;
                            ptr_global <= rdata[5];
                            state      <= SEND_ADDR;
                        end
                    end else begin
                        // Leaf. A leaf in the first table is a 4 MB page, and
                        // its low 10 PPN bits must be 0 (4 MB aligned).
                        if (level && rdata[19:10] != 10'd0) page_fault <= 1'b1;
                        leaf_pte    <= rdata;
                        // G on a pointer makes everything below it global
                        leaf_pte[5] <= rdata[5] | ptr_global;
                        leaf_super  <= level;
                    end
                end

                FINISH: state <= IDLE;
            endcase
        end
    end

endmodule
