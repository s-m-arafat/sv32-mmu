// Simple read-only memory with an AXI read port and random delays.
// Simulation only. The testbench writes to mem and bus_error directly.

module axi_mem (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        arvalid,
    output logic        arready,
    input  logic [33:0] araddr,
    output logic        rvalid,
    input  logic        rready,
    output logic [31:0] rdata,
    output logic [1:0]  rresp
);

    // Associative arrays: only the words we write use memory, so the full
    // 34-bit address space can be modelled.
    logic [31:0] mem       [logic [33:0]];
    bit          bus_error [logic [33:0]];

    int read_count;      // the testbench uses this to tell a TLB hit from a walk

    logic        busy;
    logic [33:0] addr;
    int          delay;

    // Words never written read as 0, which is an invalid PTE
    function automatic logic [31:0] read_word(logic [33:0] a);
        return mem.exists(a) ? mem[a] : 32'd0;
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            arready    <= 1'b0;
            rvalid     <= 1'b0;
            rdata      <= '0;
            rresp      <= '0;
            busy       <= 1'b0;
            read_count <= 0;
        end else if (!busy) begin
            if (arvalid && arready) begin
                arready    <= 1'b0;
                busy       <= 1'b1;
                addr       <= araddr;
                delay      <= $urandom_range(3);
                read_count <= read_count + 1;
            end else begin
                arready <= 1'($urandom_range(1));
            end
        end else if (!rvalid) begin
            if (delay > 0) begin
                delay <= delay - 1;
            end else begin
                rvalid <= 1'b1;
                // On an error still return the stored word, which can look like
                // a good PTE. A walker that ignores rresp is then caught.
                rdata  <= read_word(addr);
                rresp  <= bus_error.exists(addr) ? 2'b10 : 2'b00;
            end
        end else if (rready) begin
            rvalid <= 1'b0;
            busy   <= 1'b0;
        end
    end

    // The master must hold arvalid and araddr until arready
    ar_stable: assert property (@(posedge clk) disable iff (!rst_n)
        arvalid && !arready |=> arvalid && $stable(araddr))
        else $fatal(1, "AR changed before arready");

endmodule
