// Sv32 MMU: takes one virtual address at a time and returns a 34-bit physical
// address or a fault.
//
//   IDLE   accept a request and save it
//   LOOKUP translation off, or TLB hit: answer now. TLB miss: start a walk
//   WALK   wait for the page-table walker, then answer

module mmu (
    input  logic        clk,
    input  logic        rst_n,

    // CSR values from the core, sampled together with the request
    input  logic [31:0] satp,          // {MODE, ASID[8:0], PPN[21:0]}
    input  logic [1:0]  priv,          // 0 = U, 1 = S, 3 = M
    input  logic        sum,           // S-mode may load/store user pages
    input  logic        mxr,           // loads may read execute-only pages
    input  logic        sfence,        // 1-cycle pulse, flushes the whole TLB

    input  logic        req_valid,
    output logic        req_ready,
    input  logic [31:0] req_va,
    input  logic [1:0]  req_access,    // 0 = fetch, 1 = load, 2 = store

    output logic        resp_valid,    // 1-cycle pulse, there is no resp_ready
    output logic [33:0] resp_pa,       // only meaningful when there is no fault
    output logic        resp_page_fault,
    output logic        resp_access_fault,

    output logic        arvalid,
    input  logic        arready,
    output logic [33:0] araddr,
    input  logic        rvalid,
    output logic        rready,
    input  logic [31:0] rdata,
    input  logic [1:0]  rresp
);

    localparam logic [1:0] FETCH = 2'd0, LOAD = 2'd1, STORE = 2'd2;
    localparam logic [1:0] PRIV_U = 2'd0, PRIV_M = 2'd3;

    typedef enum logic [1:0] {IDLE, LOOKUP, WALK} state_t;
    state_t state;

    // The saved request
    logic [31:0] va, satp_q;
    logic [1:0]  access, priv_q;
    logic        sum_q, mxr_q;

    logic        tlb_hit, tlb_super;
    logic [31:0] tlb_pte;

    logic        walk_start, walk_done, walk_super;
    logic        walk_page_fault, walk_access_fault;
    logic [31:0] walk_pte;

    logic        fill_valid;
    logic        flushed_in_walk;

    // M-mode, or satp.MODE = 0, means no translation
    logic bare;
    assign bare = !satp_q[31] || (priv_q == PRIV_M);

    assign req_ready  = (state == IDLE);
    assign walk_start = (state == LOOKUP) && !bare && !tlb_hit;

    // The PTE being used comes from the TLB or from the walker. After this mux
    // the permission check and the address are the same for both.
    /* verilator lint_off UNUSEDSIGNAL */  // V, G and RSW are not needed here
    logic [31:0] pte;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        is_super;
    assign pte      = (state == WALK) ? walk_pte   : tlb_pte;
    assign is_super = (state == WALK) ? walk_super : tlb_super;

    // Permission check on the leaf PTE
    logic pte_d, pte_a, pte_u, pte_x, pte_w, pte_r;
    assign {pte_d, pte_a} = pte[7:6];
    assign {pte_u, pte_x, pte_w, pte_r} = pte[4:1];

    logic allowed;
    always_comb begin
        case (access)
            FETCH:   allowed = pte_x;
            LOAD:    allowed = pte_r || (mxr_q && pte_x);
            STORE:   allowed = pte_w && pte_d;   // software must set D first
            default: allowed = 1'b0;
        endcase

        if (!pte_a) allowed = 1'b0;              // software must set A first

        if (priv_q == PRIV_U) begin
            if (!pte_u) allowed = 1'b0;
        end else if (pte_u) begin
            // S-mode touching a user page: loads and stores need SUM,
            // fetching is never allowed
            if (!sum_q || access == FETCH) allowed = 1'b0;
        end
    end

    // A 4 MB page keeps 22 offset bits from the VA, a 4 KB page keeps 12
    logic [33:0] translated_pa;
    assign translated_pa = is_super ? {pte[31:20], va[21:0]}
                                    : {pte[31:10], va[11:0]};

    // Never cache a fault, so after software repairs an invalid PTE the retry
    // walks again. If SFENCE arrived during the walk, the PTE we read may be
    // older than the fence, so answer this request but do not cache it.
    assign fill_valid = (state == WALK) && walk_done && !flushed_in_walk
                     && !walk_page_fault && !walk_access_fault && allowed;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= IDLE;
            va                <= '0;
            satp_q            <= '0;
            access            <= '0;
            priv_q            <= '0;
            sum_q             <= 1'b0;
            mxr_q             <= 1'b0;
            flushed_in_walk   <= 1'b0;
            resp_valid        <= 1'b0;
            resp_pa           <= '0;
            resp_page_fault   <= 1'b0;
            resp_access_fault <= 1'b0;
        end else begin
            resp_valid <= 1'b0;     // default, makes resp_valid a 1-cycle pulse

            case (state)
                IDLE: if (req_valid) begin
                    va     <= req_va;
                    satp_q <= satp;
                    access <= req_access;
                    priv_q <= priv;
                    sum_q  <= sum;
                    mxr_q  <= mxr;
                    state  <= LOOKUP;
                end

                LOOKUP: begin
                    flushed_in_walk <= 1'b0;
                    if (bare || tlb_hit) begin
                        resp_valid        <= 1'b1;
                        resp_pa           <= bare ? {2'b00, va} : translated_pa;
                        resp_page_fault   <= !bare && !allowed;
                        resp_access_fault <= 1'b0;
                        state             <= IDLE;
                    end else begin
                        state <= WALK;
                    end
                end

                WALK: begin
                    if (sfence) flushed_in_walk <= 1'b1;
                    if (walk_done) begin
                        resp_valid        <= 1'b1;
                        resp_pa           <= translated_pa;
                        // leaf_pte is stale after an access fault, so do not
                        // report a page fault from it
                        resp_page_fault   <= !walk_access_fault
                                          && (walk_page_fault || !allowed);
                        resp_access_fault <= walk_access_fault;
                        state             <= IDLE;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

    tlb u_tlb (
        .clk, .rst_n,
        .flush       (sfence),
        .lookup_vpn  (va[31:12]),
        .lookup_asid (satp_q[30:22]),
        .hit         (tlb_hit),
        .hit_pte     (tlb_pte),
        .hit_super   (tlb_super),
        .fill_valid,
        .fill_vpn    (va[31:12]),
        .fill_asid   (satp_q[30:22]),
        .fill_pte    (walk_pte),
        .fill_super  (walk_super)
    );

    ptw u_ptw (
        .clk, .rst_n,
        .start        (walk_start),
        .vpn          (va[31:12]),
        .root_ppn     (satp_q[21:0]),
        .done         (walk_done),
        .leaf_pte     (walk_pte),
        .leaf_super   (walk_super),
        .page_fault   (walk_page_fault),
        .access_fault (walk_access_fault),
        .arvalid, .arready, .araddr,
        .rvalid, .rready, .rdata, .rresp
    );

endmodule
