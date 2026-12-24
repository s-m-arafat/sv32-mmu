// Self-checking testbench. Every request goes to the MMU and to
// ref_translate(), a separate software model that walks the same memory and has
// no TLB. The two answers must match.

module tb_mmu;

    localparam logic [1:0] FETCH = 2'd0, LOAD = 2'd1, STORE = 2'd2;
    localparam logic [1:0] PRIV_U = 2'd0, PRIV_S = 2'd1, PRIV_M = 2'd3;

    // PTE flag bits
    localparam logic [9:0] V = 10'h01, R = 10'h02, W = 10'h04, X = 10'h08,
                           U = 10'h10, G = 10'h20, A = 10'h40, D = 10'h80;
    localparam logic [9:0] RWXAD = V | R | W | X | A | D;

    logic        clk = 0, rst_n = 0;
    logic [31:0] satp = 0;
    logic [1:0]  priv = PRIV_S;
    logic        sum = 0, mxr = 0, sfence = 0;
    logic        req_valid = 0, req_ready;
    logic [31:0] req_va = 0;
    logic [1:0]  req_access = LOAD;
    logic        resp_valid, resp_page_fault, resp_access_fault;
    logic [33:0] resp_pa;
    logic        arvalid, arready, rvalid, rready;
    logic [33:0] araddr;
    logic [31:0] rdata;
    logic [1:0]  rresp;

    always #5 clk = ~clk;

    mmu     dut    (.*);
    axi_mem memory (.*);

    // The requester counts pulses, so a 2-cycle resp_valid would be two answers
    resp_pulse: assert property (@(posedge clk) disable iff (!rst_n)
        resp_valid |=> !resp_valid)
        else $fatal(1, "resp_valid longer than one cycle");

    int errors = 0;
    int n_ok = 0, n_page_fault = 0, n_access_fault = 0, n_tlb_hit = 0;
    int n_sfence_in_walk = 0;

    // ---------------------------------------------------------------- helpers

    function automatic logic [31:0] make_pte(logic [21:0] ppn, logic [9:0] flags);
        return {ppn, flags};
    endfunction

    function automatic logic [31:0] make_satp(logic [8:0] asid, logic [21:0] ppn);
        return {1'b1, asid, ppn};
    endfunction

    // Write entry number idx of the table that lives in page ppn
    task automatic write_pte(logic [21:0] ppn, logic [9:0] idx, logic [31:0] value);
        memory.mem[{ppn, idx, 2'b00}] = value;
    endtask

    task automatic pulse_sfence();
        sfence <= 1;
        @(posedge clk);
        sfence <= 0;
    endtask

    // -------------------------------------------------------- reference model
    // Follows the steps in "Virtual Address Translation Process" of the
    // privileged spec. n_reads is how many PTEs a walk without a TLB reads.

    task automatic ref_translate(
        input  logic [31:0] va,
        input  logic [1:0]  access,
        output logic [33:0] pa,
        output bit          page_fault,
        output bit          access_fault,
        output int          n_reads
    );
        logic [33:0] table_base, pte_addr;
        logic [31:0] pte;
        int          level;

        pa = 0; page_fault = 0; access_fault = 0; n_reads = 0;

        if (!satp[31] || priv == PRIV_M) begin
            pa = 34'(va);
            return;
        end

        table_base = 34'(satp[21:0]) * 4096;
        level = 1;
        forever begin
            pte_addr = table_base + 4 * 34'((va >> (12 + 10 * level)) % 1024);
            n_reads++;
            if (memory.bus_error.exists(pte_addr)) begin access_fault = 1; return; end
            pte = memory.read_word(pte_addr);

            if ((pte & 1) == 0)       begin page_fault = 1; return; end
            if ((pte & 6) == 4)       begin page_fault = 1; return; end  // W, no R
            if ((pte & 'hA) != 0)     break;                             // leaf
            if ((pte & 'hD0) != 0)    begin page_fault = 1; return; end  // D/A/U
            if (level == 0)           begin page_fault = 1; return; end
            level--;
            table_base = 34'(pte >> 10) * 4096;
        end

        // Everything that makes a leaf unusable for this access
        if (level == 1 && (pte >> 10) % 1024 != 0)                  page_fault = 1;
        if (priv == PRIV_U && (pte & 32'(U)) == 0)                  page_fault = 1;
        if (priv == PRIV_S && (pte & 32'(U)) != 0
                           && (access == FETCH || !sum))            page_fault = 1;
        if (access == FETCH && (pte & 32'(X)) == 0)                 page_fault = 1;
        if (access == STORE && (pte & 32'(W)) == 0)                 page_fault = 1;
        if (access == LOAD  && (pte & 32'(R)) == 0
                            && !(mxr && (pte & 32'(X)) != 0))       page_fault = 1;
        if ((pte & 32'(A)) == 0)                                    page_fault = 1;
        if (access == STORE && (pte & 32'(D)) == 0)                 page_fault = 1;

        // Physical page start + offset inside the page
        if (level == 1) pa = 34'(pte >> 10) * 4096 + 34'(va % (1 << 22));
        else            pa = 34'(pte >> 10) * 4096 + 34'(va % (1 << 12));
    endtask

    // ------------------------------------------------------------ one request
    // expected_reads: exact number of PTE reads the MMU should do (0 = TLB hit).
    // -1 means "either a TLB hit or a full walk is fine".

    task automatic check(logic [31:0] va, logic [1:0] access, int expected_reads = -1);
        logic [33:0] ref_pa;
        bit          ref_pf, ref_af;
        int          ref_reads, reads, cycles;
        bit          bad;
        logic [31:0] saved_satp;
        logic [1:0]  saved_priv;
        logic        saved_sum, saved_mxr;

        ref_translate(va, access, ref_pa, ref_pf, ref_af, ref_reads);

        reads      = memory.read_count;
        req_va     <= va;
        req_access <= access;
        req_valid  <= 1;
        do @(posedge clk); while (!req_ready);
        req_valid  <= 0;

        // The MMU must work from its saved copy of the request, so invert every
        // input while it is busy. The falling edge is far from the clock edge
        // on which the MMU samples, so there is no race.
        saved_satp = satp; saved_priv = priv; saved_sum = sum; saved_mxr = mxr;
        @(negedge clk);
        satp = ~satp; priv = ~priv; sum = ~sum; mxr = ~mxr;
        req_va = ~va; req_access = ~access;

        cycles = 0;
        do begin
            @(posedge clk);
            cycles++;
            if (cycles > 200) $fatal(1, "no response for va=%h", va);
        end while (!resp_valid);
        reads = memory.read_count - reads;
        satp = saved_satp; priv = saved_priv; sum = saved_sum; mxr = saved_mxr;

        bad = (resp_page_fault != ref_pf) || (resp_access_fault != ref_af);
        if (!ref_pf && !ref_af && resp_pa != ref_pa) bad = 1;
        if (expected_reads >= 0) begin
            if (reads != expected_reads) bad = 1;
        end else begin
            if (reads != 0 && reads != ref_reads) bad = 1;
        end

        if (bad) begin
            errors++;
            $display("ERROR t=%0t va=%h access=%0d priv=%0d sum=%b mxr=%b satp=%h",
                     $time, va, access, priv, sum, mxr, satp);
            $display("  got      pa=%h page_fault=%b access_fault=%b reads=%0d",
                     resp_pa, resp_page_fault, resp_access_fault, reads);
            $display("  expected pa=%h page_fault=%b access_fault=%b reads=%0d (walk %0d)",
                     ref_pa, ref_pf, ref_af, expected_reads, ref_reads);
            if (errors >= 10) $fatal(1, "too many errors, stopping");
        end

        if (ref_af)      n_access_fault++;
        else if (ref_pf) n_page_fault++;
        else             n_ok++;
        if (reads == 0 && ref_reads != 0) n_tlb_hit++;
    endtask

    // --------------------------------------------------------- directed tests
    // Tables: root in page ROOT, second level in page L0. Both are above 4 GB
    // so that the top two physical address bits are tested too. L0 is also
    // 4 MB aligned, so test_all_flags can use it as a superpage target.

    localparam logic [21:0] ROOT = 22'h300010, L0 = 22'h200400;

    task automatic test_bare();
        $display("bare mode and M-mode");
        satp = 0;                    priv = PRIV_S; check(32'hDEAD_BEEC, LOAD, 0);
        satp = make_satp(1, ROOT);   priv = PRIV_M; check(32'hFFFF_FFFC, STORE, 0);
        priv = PRIV_S;
    endtask

    // Every value of the 8 flag bits, at both levels, for every privilege, SUM,
    // MXR and access type. Small enough to test all of them.
    task automatic test_all_flags();
        $display("all PTE flag combinations");
        satp = make_satp(1, ROOT);
        for (int level = 0; level < 2; level++) begin
            for (int flags = 0; flags < 256; flags++) begin
                write_pte(L0, 5, make_pte(22'h3ABCDE, level == 0 ? 10'(flags) : RWXAD));
                write_pte(ROOT, 1, make_pte(L0, level == 1 ? 10'(flags) : V));
                for (int mode = 0; mode < 8; mode++) begin
                    {priv[0], sum, mxr} = 3'(mode);
                    for (int access = 0; access < 3; access++) begin
                        pulse_sfence();
                        check(32'h0040_5678, 2'(access));
                    end
                end
            end
        end
        priv = PRIV_S; sum = 0; mxr = 0;
    endtask

    task automatic test_tlb_hit();
        $display("TLB hits: permissions still checked, superpage covers 4 MB");
        write_pte(ROOT, 1, make_pte(L0, V));
        write_pte(L0, 5, make_pte(22'h12345, V | R | A));
        write_pte(L0, 6, make_pte(22'h12346, V | R | W | A));
        write_pte(ROOT, 2, make_pte(22'h3FFC00, RWXAD));
        write_pte(ROOT, 3, make_pte(22'h3FFC01, RWXAD));    // misaligned 4 MB page
        pulse_sfence();
        check(32'h0040_5000, LOAD, 2);
        check(32'h0040_5FFC, LOAD, 0);
        check(32'h0040_5000, STORE, 0);     // read-only page
        check(32'h0040_5000, FETCH, 0);     // not executable
        priv = PRIV_U;
        check(32'h0040_5000, LOAD, 0);      // not a user page
        priv = PRIV_S;
        check(32'h0040_6000, STORE, 2);     // D=0: fault, not cached
        check(32'h0040_6000, LOAD, 2);
        check(32'h0040_6000, STORE, 0);     // D=0 seen in the cached entry
        check(32'h0080_0000, LOAD, 1);
        check(32'h00BF_FFFC, STORE, 0);
        check(32'h00C0_0000, LOAD, 1);
        check(32'h00C0_0000, LOAD, 1);
    endtask

    task automatic test_fault_not_cached();
        $display("fault, repair the PTE, retry without SFENCE");
        write_pte(L0, 7, 0);
        check(32'h0040_7000, LOAD, 2);
        write_pte(L0, 7, make_pte(22'h777, RWXAD));
        check(32'h0040_7000, LOAD, 2);
    endtask

    task automatic test_bus_error();
        $display("bus error at each level");
        pulse_sfence();
        memory.bus_error[{ROOT, 10'd1, 2'b00}] = 1;
        check(32'h0040_5000, LOAD, 1);
        memory.bus_error.delete();
        memory.bus_error[{L0, 10'd5, 2'b00}] = 1;
        check(32'h0040_5000, LOAD, 2);
        memory.bus_error.delete();
        check(32'h0040_5000, LOAD, 2);
    endtask

    task automatic test_asid_and_global();
        localparam logic [21:0] ROOT2 = 22'h20, L0B = 22'h21;
        $display("ASID and global pages");
        write_pte(L0,  8, make_pte(22'h100, RWXAD));
        write_pte(L0B, 8, make_pte(22'h200, RWXAD));        // same VA, other page
        write_pte(ROOT2, 1, make_pte(L0B, V));
        // Same mapping in both address spaces: 4 = global superpage,
        // 5 = global through the G bit of the pointer
        write_pte(ROOT,  4, make_pte(22'h400, RWXAD | G));
        write_pte(ROOT2, 4, make_pte(22'h400, RWXAD | G));
        write_pte(ROOT,  5, make_pte(L0, V | G));
        write_pte(ROOT2, 5, make_pte(L0, V | G));
        pulse_sfence();
        satp = make_satp(1, ROOT);
        check(32'h0040_8000, LOAD, 2);
        check(32'h0100_0000, LOAD, 1);
        check(32'h0140_8000, LOAD, 2);
        satp = make_satp(2, ROOT2);
        check(32'h0040_8000, LOAD, 2);      // must not hit the entry of ASID 1
        check(32'h0100_0000, LOAD, 0);      // global: hits
        check(32'h0140_8000, LOAD, 0);
        satp = make_satp(1, ROOT);
        check(32'h0040_8000, LOAD, 0);      // still there, no flush needed
    endtask

    // The other tests use few table indexes and only ASIDs 1 and 2, so they would
    // miss an upper bit that is not connected. Here one page is mapped, then
    // each VPN and ASID bit is flipped alone: the result must be a fault.
    task automatic test_every_address_bit();
        localparam logic [21:0] ROOT3 = 22'h30, L0C = 22'h31, EMPTY = 22'h32;
        localparam logic [31:0] VA = 32'hA955_A000;
        localparam logic [8:0]  ASID = 9'h0AA;
        $display("every VPN bit, ASID bit and superpage alignment bit");
        write_pte(ROOT3, VA[31:22], make_pte(L0C, V));
        write_pte(L0C,   VA[21:12], make_pte(22'h155555, RWXAD));
        satp = make_satp(ASID, ROOT3);
        check(VA, LOAD, 2);
        for (int b = 12; b < 32; b++) check(VA ^ (32'd1 << b), LOAD, b >= 22 ? 1 : 2);
        for (int b = 0; b < 9; b++) begin
            satp = make_satp(ASID ^ (9'd1 << b), EMPTY);
            check(VA, LOAD, 1);
        end
        satp = make_satp(ASID, ROOT3);
        for (int b = 0; b < 10; b++) begin
            write_pte(ROOT3, 0, make_pte(22'd1 << b, RWXAD));   // misaligned
            check(32'h0, LOAD, 1);
        end
        check(VA, LOAD, 0);                 // the good page is still cached
        satp = make_satp(1, ROOT);
    endtask

    task automatic test_replacement();
        $display("round-robin replacement and SFENCE");
        for (int i = 0; i < 17; i++)
            write_pte(L0, 10'(100 + i), make_pte(22'(1000 + i), RWXAD));
        pulse_sfence();
        for (int i = 0; i < 16; i++) check(32'h0046_4000 + (i << 12), LOAD, 2);
        for (int i = 0; i < 16; i++) check(32'h0046_4000 + (i << 12), LOAD, 0);
        check(32'h0047_4000, LOAD, 2);      // page 16 replaces page 0
        check(32'h0046_5000, LOAD, 0);      // page 1 is still cached
        check(32'h0046_4000, LOAD, 2);      // page 0 is gone, now replaces page 1
        check(32'h0046_5000, LOAD, 2);
        check(32'h0046_7000, LOAD, 0);
        pulse_sfence();
        check(32'h0046_7000, LOAD, 2);
    endtask

    task automatic test_sfence_during_walk();
        $display("SFENCE during a walk: result must not be cached");
        for (int i = 0; i < 100; i++) begin
            pulse_sfence();
            fork
                check(32'h0040_5000, LOAD, 2);
                begin
                    // Try many different moments: early in the walk, on the same
                    // edge as the TLB fill, or just after it. In every case the
                    // TLB must be empty afterwards.
                    wait (arvalid);
                    repeat ($urandom_range(12)) @(posedge clk);
                    if (!req_ready) n_sfence_in_walk++;
                    pulse_sfence();
                end
            join
            check(32'h0040_5000, LOAD, 2);
        end
    endtask

    // ----------------------------------------------------------- random tests
    // Two address spaces (ASID 1 and 2). Root entries 0-3 are private to each,
    // entries 4-7 are identical in both. Only the shared half may use G,
    // because software must not call a page global if it differs.

    function automatic logic [9:0] random_leaf_flags();
        logic [9:0] f;
        // Mostly usable pages, otherwise nearly every request would fault
        if ($urandom_range(3) != 0) f = V | R | A | D | (10'($urandom) & (W | X | U));
        else                        f = 10'($urandom);
        return f & ~G;
    endfunction

    task automatic build_random_tables();
        logic [21:0] root [2];
        logic [21:0] table_ppn;
        logic [31:0] entry;
        logic [9:0]  g;

        memory.mem.delete();
        memory.bus_error.delete();
        root[0] = 22'h300000;
        root[1] = 22'h000001;
        for (int space = 0; space < 2; space++) begin
            for (int i = 0; i < 8; i++) begin
                if (space == 1 && i >= 4) begin
                    entry = memory.read_word({root[0], 10'(i), 2'b00});   // shared
                    write_pte(root[1], 10'(i), entry);
                    continue;
                end
                g = (i >= 4 && $urandom_range(1) == 1) ? G : 10'd0;
                if ($urandom_range(3) == 0) begin
                    // superpage, misaligned one time in eight
                    entry = make_pte({12'($urandom), 10'd0}, random_leaf_flags() | g);
                    if ($urandom_range(7) == 0) entry[19:10] = 10'($urandom);
                end else begin
                    table_ppn = 22'h100000 + 22'(space * 16 + i);
                    entry = make_pte(table_ppn, V | g);
                    for (int j = 0; j < 4; j++) begin
                        write_pte(table_ppn, 10'(j), make_pte(22'($urandom),
                                  random_leaf_flags() | (i >= 4 ? 10'($urandom) & G : 10'd0)));
                        if ($urandom_range(15) == 0)
                            memory.bus_error[{table_ppn, 10'(j), 2'b00}] = 1;
                    end
                end
                write_pte(root[space], 10'(i), entry);
            end
        end
    endtask

    task automatic test_random(int rounds, int requests);
        logic [31:0] va;
        $display("random: %0d page tables, %0d requests each", rounds, requests);
        for (int n = 0; n < rounds; n++) begin
            build_random_tables();
            pulse_sfence();
            for (int k = 0; k < requests; k++) begin
                satp = ($urandom_range(1) == 1) ? make_satp(1, 22'h300000)
                                                : make_satp(2, 22'h000001);
                priv = ($urandom_range(1) == 1) ? PRIV_S : PRIV_U;
                sum  = 1'($urandom);
                mxr  = 1'($urandom);
                // few pages, so the same ones come back and hit the TLB
                va = {7'd0, 3'($urandom), 8'd0, 2'($urandom), 12'($urandom)};
                if ($urandom_range(63) == 0) pulse_sfence();
                check(va, 2'($urandom_range(2)));
            end
        end
    endtask

    // ------------------------------------------------------------------- main

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("mmu.vcd");
            $dumpvars(0, tb_mmu);
        end
        repeat (3) @(posedge clk);
        rst_n <= 1;
        @(posedge clk);

        test_bare();
        test_all_flags();
        test_tlb_hit();
        test_fault_not_cached();
        test_bus_error();
        test_asid_and_global();
        test_every_address_bit();
        test_replacement();
        test_sfence_during_walk();
        test_random(200, 200);

        $display("translated=%0d page_fault=%0d access_fault=%0d tlb_hit=%0d sfence_in_walk=%0d",
                 n_ok, n_page_fault, n_access_fault, n_tlb_hit, n_sfence_in_walk);
        // $fatal makes the simulator exit with an error code, so make fails too
        if (errors != 0) $fatal(1, "FAIL: %0d errors", errors);
        $display("PASS: %0d checks", n_ok + n_page_fault + n_access_fault);
        $finish;
    end

endmodule
