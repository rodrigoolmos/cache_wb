//
// Microcredencial en Diseño de Procesadores con Arquitectura Abierta
// Cátedra UPM-INDRA en Microelectrónica
//
// Author: Alfonso Rodríguez <alfonso.rodriguezm@upm.es>
// Date: April 2025
//

module tb_cache #(
    parameter int AddrWidth = 32,
    parameter int DataWidth = 32,
    parameter int CacheSize = 1024,
    parameter int BlockSize = 64,
    parameter int CacheWays = 2,
    parameter int MemSize = 8192,
    parameter int Latency = 100,
    parameter int Iterations = 512,
    parameter int RandomOps = 64
);

    // Configure simulation
    timeunit 10ns;
    timeprecision 10ps;

    localparam int WordBytes      = DataWidth >> 3;
    localparam int BlockWords     = BlockSize / WordBytes;
    localparam int MemWords       = MemSize / WordBytes;
    localparam int CacheSets      = CacheSize / (BlockSize * CacheWays);
    localparam int SetStrideWords = CacheSets * BlockWords;
    localparam int MemBlocks      = MemWords / BlockWords;
    localparam int TagsPerSetInMemory = MemWords / SetStrideWords;
    localparam int BackToBackOps  = 8;

    // Signals for the simulation
    logic clk;
    logic rst_n;
    logic cpu_req;
    logic cpu_gnt;
    logic cpu_rw;
    logic [AddrWidth-1:0] cpu_addr;
    logic [DataWidth-1:0] cpu_wdata;
    logic [DataWidth-1:0] cpu_rdata;
    logic mem_req;
    logic mem_gnt;
    logic mem_rw;
    logic [AddrWidth-1:0] mem_addr;
    logic [DataWidth-1:0] mem_wdata;
    logic [DataWidth-1:0] mem_rdata;

    // Shadow memory for verification
    logic [DataWidth-1:0] shadow_mem [0:MemWords-1] = '{default: '0};

    // Signals to measure time
    time t0, tf;
    int mem_read_beat_count;
    int mem_write_beat_count;

    initial begin
        if (DataWidth <= 0 || (DataWidth % 8) != 0) begin
            $fatal(1, "[TESTBENCH] DataWidth must be a positive multiple of 8, got %0d", DataWidth);
        end
        if (BlockSize <= 0 || (BlockSize % WordBytes) != 0) begin
            $fatal(1, "[TESTBENCH] BlockSize must be a positive multiple of the word size, got %0d", BlockSize);
        end
        if (CacheWays <= 0 || (CacheWays & (CacheWays - 1)) != 0) begin
            $fatal(1, "[TESTBENCH] CacheWays must be a power of 2, got %0d", CacheWays);
        end
        if (CacheSize <= 0 || (CacheSize % (BlockSize * CacheWays)) != 0) begin
            $fatal(1, "[TESTBENCH] CacheSize must be a positive multiple of BlockSize*CacheWays, got %0d", CacheSize);
        end
        if (BlockWords <= 0 || (BlockWords & (BlockWords - 1)) != 0) begin
            $fatal(1, "[TESTBENCH] BlockWords must be a power of 2, got %0d", BlockWords);
        end
        if (CacheSets <= 0 || (CacheSets & (CacheSets - 1)) != 0) begin
            $fatal(1, "[TESTBENCH] CacheSets must be a power of 2, got %0d", CacheSets);
        end
        if (MemSize <= 0 || (MemSize % WordBytes) != 0) begin
            $fatal(1, "[TESTBENCH] MemSize must be a positive multiple of the word size, got %0d", MemSize);
        end
        if ((MemWords % BlockWords) != 0) begin
            $fatal(1, "[TESTBENCH] MemWords must be a multiple of BlockWords");
        end
        if (TagsPerSetInMemory < (CacheWays + 2)) begin
            $fatal(1,
                "[TESTBENCH] MemSize is too small for the same-set stress tests: need at least %0d tags per set, got %0d",
                CacheWays + 2, TagsPerSetInMemory
            );
        end
    end

    // Instantiate cache
    cache #(
        .AddrWidth(AddrWidth),
        .DataWidth(DataWidth),
        .CacheSize(CacheSize),
        .BlockSize(BlockSize),
        .CacheWays(CacheWays)
    ) cache_i (
        .clk_i(clk),
        .rst_ni(rst_n),
        .cpu_req_i(cpu_req),
        .cpu_gnt_o(cpu_gnt),
        .cpu_rw_i(cpu_rw),
        .cpu_addr_i(cpu_addr),
        .cpu_wdata_i(cpu_wdata),
        .cpu_rdata_o(cpu_rdata),
        .mem_req_o(mem_req),
        .mem_gnt_i(mem_gnt),
        .mem_rw_o(mem_rw),
        .mem_addr_o(mem_addr),
        .mem_wdata_o(mem_wdata),
        .mem_rdata_i(mem_rdata)
    );

    // Instantiate main memory
    slow_mem #(
        .AddrWidth(AddrWidth),
        .DataWidth(DataWidth),
        .MemSize(MemSize),
        .Latency(Latency)
    ) mem_i (
        .clk_i(clk),
        .rst_ni(rst_n),
        .mem_req_i(mem_req),
        .mem_gnt_o(mem_gnt),
        .mem_rw_i(mem_rw),
        .mem_addr_i(mem_addr),
        .mem_wdata_i(mem_wdata),
        .mem_rdata_o(mem_rdata)
    );

    function automatic logic [DataWidth-1:0] pattern_for_addr(int addr);
        pattern_for_addr = 32'h1BAD_F00D ^ addr ^ (addr << 6);
    endfunction

    function automatic int random_block_base(int required_blocks = 1);
        int max_start_block;
        if (required_blocks <= 0 || required_blocks > MemBlocks) begin
            $fatal(1, "[TESTBENCH] Invalid block request: %0d", required_blocks);
        end
        max_start_block = MemBlocks - required_blocks;
        random_block_base = $urandom_range(0, max_start_block) * BlockWords;
    endfunction

    function automatic int same_set_addr(int set_idx, int tag_slot, int word_offset = 0);
        same_set_addr = set_idx * BlockWords + tag_slot * SetStrideWords + word_offset;
    endfunction

    task automatic check_addr_range(int addr, string origin);
        assert (addr >= 0 && addr < MemWords)
        else $fatal(1, "[TESTBENCH] %s Address out of range: %0d", origin, addr);
    endtask

    task automatic initialize_backing_store();
        for (int i = 0; i < MemWords; i++) begin
            shadow_mem[i] = pattern_for_addr(i);
            mem_i.ram_i.mem[i] = pattern_for_addr(i);
        end
    endtask

    task automatic apply_reset();
        rst_n = 1'b0;
        cpu_req = 1'b0;
        cpu_rw = 1'b0;
        cpu_addr = '0;
        cpu_wdata = '0;
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);
    endtask

    task automatic prepare_test(string test_name);
        $display("[TESTBENCH] Starting %s...", test_name);
        initialize_backing_store();
        apply_reset();
    endtask

    task automatic wait_cpu_grant();
        wait (cpu_gnt === 1'b1);
        @(negedge clk);
    endtask

    task automatic wait_cpu_request_done();
        wait (cpu_gnt === 1'b0);
        @(negedge clk);
    endtask

    task automatic assert_mem_delta(
        int reads_before,
        int writes_before,
        int expected_reads,
        int expected_writes,
        string test_type
    );
        int actual_reads;
        int actual_writes;
        actual_reads = mem_read_beat_count - reads_before;
        actual_writes = mem_write_beat_count - writes_before;

        assert (actual_reads == expected_reads)
        else $fatal(1,
            "[TESTBENCH] %s Unexpected memory reads: expected %0d, got %0d",
            test_type, expected_reads, actual_reads
        );
        assert (actual_writes == expected_writes)
        else $fatal(1,
            "[TESTBENCH] %s Unexpected memory writes: expected %0d, got %0d",
            test_type, expected_writes, actual_writes
        );
    endtask

    task automatic check_backing_word(int addr, logic [DataWidth-1:0] expected, string test_type);
        check_addr_range(addr, test_type);
        assert (mem_i.ram_i.mem[addr] == expected)
        else $fatal(1,
            "[TESTBENCH] %s Backing memory mismatch at addr %08x: expected %08x, got %08x",
            test_type, addr, expected, mem_i.ram_i.mem[addr]
        );
    endtask

    task automatic store_trans(logic [DataWidth-1:0] data, int addr);
        check_addr_range(addr, "STORE_TRANS");
        shadow_mem[addr] = data;
    endtask

    task automatic write_req(logic [DataWidth-1:0] data, int addr);
        check_addr_range(addr, "WRITE_REQ");
        cpu_req = 1'b1;
        cpu_rw = 1'b1;
        cpu_addr = addr;
        cpu_wdata = data;
        t0 = $time;
        wait_cpu_grant();
        wait_cpu_request_done();
        cpu_req = 1'b0;
        store_trans(data, addr);
        tf = $time;
        // $display("[TESTBENCH] W (cycles=%04d, addr=%08x, data=%08x)", tf-t0, cpu_addr, cpu_wdata);
    endtask

    task automatic verify_integrity(int addr, logic [DataWidth-1:0] observed_data, string test_type);
        check_addr_range(addr, test_type);
        assert (shadow_mem[addr] == observed_data)
        else $fatal(1, "[TESTBENCH] %s Data mismatch at addr %08x: expected %08x, got %08x", 
            test_type, addr, shadow_mem[addr], observed_data);
    endtask

    task automatic read_req(int addr, string test_type);
        logic [DataWidth-1:0] sampled_rdata;
        check_addr_range(addr, test_type);
        cpu_req = 1'b1;
        cpu_rw = 1'b0;
        cpu_addr = addr;
        t0 = $time;
        wait_cpu_grant();
        sampled_rdata = cpu_rdata;
        wait_cpu_request_done();
        cpu_req = 1'b0;
        verify_integrity(addr, sampled_rdata, test_type);
        tf = $time;
        // $display("[TESTBENCH] R (cycles=%04d, addr=%08x, data=%08x)", tf-t0, cpu_addr, cpu_rdata);
    endtask

    task automatic cold_read_miss(int iterations = Iterations, int start_addr = 0);
        int reads_before;
        int writes_before;
        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < iterations; i++) begin
            // Accessing block-aligned addresses to ensure cold misses
            read_req(start_addr + i*BlockWords, "COLD_READ_MISS");
        end
        assert_mem_delta(reads_before, writes_before, iterations * BlockWords, 0, "COLD_READ_MISS");
    endtask

    task automatic write_miss_read_hit_same_word(int iterations = Iterations, int start_addr = 0);
        int reads_before;
        int writes_before;
        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < iterations; i++) begin
            // Accessing block-aligned addresses to ensure write misses followed by read hits
            write_req($urandom(), start_addr + i*BlockWords);
            read_req(start_addr + i*BlockWords, "WRITE_MISS_READ_HIT");
        end
        assert_mem_delta(reads_before, writes_before, iterations * BlockWords, 0, "WRITE_MISS_READ_HIT");
    endtask

    task automatic same_line_different_offsets(int iterations = Iterations, int start_addr = 0);
        int i, j, base_addr;
        for (j = 0; j < iterations/4; j++) begin
            base_addr = start_addr + j * BlockWords;
            for (i = 0; i < BlockWords; i++) begin
                write_req($urandom(), base_addr + i);
            end
            for (i = 0; i < BlockWords; i++) begin
                read_req(base_addr + i, "SAME_LINE_DIFFERENT_OFFSETS");
            end
        end
    endtask

    task automatic full_line_fill_integrity();
        int base_addr;
        int target_addr;
        int offset;
        int reads_before;
        int writes_before;

        base_addr = random_block_base();
        offset = $urandom_range(0, BlockWords - 1);
        target_addr = base_addr + offset;

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        read_req(target_addr, "FULL_LINE_FILL_INTEGRITY");
        assert_mem_delta(reads_before, writes_before, BlockWords, 0, "FULL_LINE_FILL_INTEGRITY_FIRST_ACCESS");

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < BlockWords; i++) begin
            read_req(base_addr + i, "FULL_LINE_FILL_INTEGRITY");
        end
        assert_mem_delta(reads_before, writes_before, 0, 0, "FULL_LINE_FILL_INTEGRITY_REREAD");
    endtask

    task automatic write_hit_preserves_other_words();
        int base_addr;
        int target_offset;
        int reads_before;
        int writes_before;
        logic [DataWidth-1:0] new_data;

        base_addr = random_block_base();
        target_offset = $urandom_range(0, BlockWords - 1);
        new_data = pattern_for_addr(base_addr + target_offset) ^ 32'h55AA_1234;

        read_req(base_addr, "WRITE_HIT_PRESERVES_OTHER_WORDS_FILL");

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        write_req(new_data, base_addr + target_offset);
        assert_mem_delta(reads_before, writes_before, 0, 0, "WRITE_HIT_PRESERVES_OTHER_WORDS_WRITE");

        check_backing_word(
            base_addr + target_offset,
            pattern_for_addr(base_addr + target_offset),
            "WRITE_HIT_PRESERVES_OTHER_WORDS_STALE_BACKING"
        );

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < BlockWords; i++) begin
            read_req(base_addr + i, "WRITE_HIT_PRESERVES_OTHER_WORDS");
        end
        assert_mem_delta(reads_before, writes_before, 0, 0, "WRITE_HIT_PRESERVES_OTHER_WORDS_REREAD");
    endtask

    task automatic same_set_conflict();
        int set_idx;
        int addr_new;
        int reads_before;
        int writes_before;

        set_idx = $urandom_range(0, CacheSets - 1);

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < CacheWays; i++) begin
            read_req(same_set_addr(set_idx, i), "SAME_SET_CONFLICT");
        end
        assert_mem_delta(reads_before, writes_before, CacheWays * BlockWords, 0, "SAME_SET_CONFLICT_FILL");

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < CacheWays; i++) begin
            read_req(same_set_addr(set_idx, i), "SAME_SET_CONFLICT");
        end
        assert_mem_delta(reads_before, writes_before, 0, 0, "SAME_SET_CONFLICT_HITS");

        addr_new = same_set_addr(set_idx, CacheWays);
        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        read_req(addr_new, "SAME_SET_CONFLICT");
        assert_mem_delta(reads_before, writes_before, BlockWords, 0, "SAME_SET_CONFLICT_EVICT");

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < CacheWays; i++) begin
            read_req(same_set_addr(set_idx, i), "SAME_SET_CONFLICT");
        end
        assert_mem_delta(reads_before, writes_before, BlockWords, 0, "SAME_SET_CONFLICT_RELOAD_ONE_VICTIM");
    endtask

    task automatic clean_eviction_no_writeback();
        int set_idx;
        int reads_before;
        int writes_before;

        set_idx = $urandom_range(0, CacheSets - 1);
        for (int i = 0; i < CacheWays; i++) begin
            read_req(same_set_addr(set_idx, i), "CLEAN_EVICTION_NO_WRITEBACK");
        end

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        read_req(same_set_addr(set_idx, CacheWays), "CLEAN_EVICTION_NO_WRITEBACK");
        assert_mem_delta(reads_before, writes_before, BlockWords, 0, "CLEAN_EVICTION_NO_WRITEBACK");
    endtask

    task automatic dirty_eviction_writeback();
        int set_idx;
        int modified_addr;
        int reads_before;
        int writes_before;
        int writtenback_count;
        logic [DataWidth-1:0] expected_data [0:CacheWays-1];

        set_idx = $urandom_range(0, CacheSets - 1);

        for (int i = 0; i < CacheWays; i++) begin
            modified_addr = same_set_addr(set_idx, i, i % BlockWords);
            expected_data[i] = pattern_for_addr(modified_addr) ^ (32'h00A5_0000 + i);
            write_req(expected_data[i], modified_addr);
        end

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        read_req(same_set_addr(set_idx, CacheWays), "DIRTY_EVICTION_WRITEBACK");
        assert_mem_delta(reads_before, writes_before, BlockWords, BlockWords, "DIRTY_EVICTION_WRITEBACK");

        writtenback_count = 0;
        for (int i = 0; i < CacheWays; i++) begin
            modified_addr = same_set_addr(set_idx, i, i % BlockWords);
            if (mem_i.ram_i.mem[modified_addr] == expected_data[i]) begin
                writtenback_count++;
            end else begin
                check_backing_word(
                    modified_addr,
                    pattern_for_addr(modified_addr),
                    "DIRTY_EVICTION_WRITEBACK_STALE_BACKING"
                );
            end
        end
        assert (writtenback_count == 1)
        else $fatal(1, "[TESTBENCH] DIRTY_EVICTION_WRITEBACK Expected exactly one dirty victim to be written back");

        for (int i = 0; i < CacheWays; i++) begin
            read_req(same_set_addr(set_idx, i, i % BlockWords), "DIRTY_EVICTION_WRITEBACK");
        end
    endtask

    task automatic dirty_both_ways();
        int set_idx;
        int modified_addr;
        int reads_before;
        int writes_before;
        logic [DataWidth-1:0] new_data;

        set_idx = $urandom_range(0, CacheSets - 1);

        for (int i = 0; i < CacheWays; i++) begin
            modified_addr = same_set_addr(set_idx, i, (i + 1) % BlockWords);
            new_data = pattern_for_addr(modified_addr) ^ (32'h1111_0000 + i);
            write_req(new_data, modified_addr);
        end

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        for (int i = 0; i < 2; i++) begin
            modified_addr = same_set_addr(set_idx, CacheWays + i, (CacheWays + i + 1) % BlockWords);
            new_data = pattern_for_addr(modified_addr) ^ (32'h3333_0000 + i);
            write_req(new_data, modified_addr);
        end
        assert_mem_delta(reads_before, writes_before, 2 * BlockWords, 2 * BlockWords, "DIRTY_BOTH_WAYS");

        for (int i = 0; i < CacheWays + 2; i++) begin
            read_req(same_set_addr(set_idx, i, (i + 1) % BlockWords), "DIRTY_BOTH_WAYS");
        end
    endtask

    task automatic back_to_back_requests();
        logic op_rw [0:BackToBackOps-1];
        int op_addr [0:BackToBackOps-1];
        logic [DataWidth-1:0] op_data [0:BackToBackOps-1];
        int base_a;
        int base_b;
        int reads_before;
        int writes_before;

        base_a = random_block_base(2);
        base_b = base_a + BlockWords;

        op_rw[0] = 1'b1; op_addr[0] = base_a;     op_data[0] = pattern_for_addr(base_a) ^ 32'hABCD_0001;
        op_rw[1] = 1'b0; op_addr[1] = base_a;     op_data[1] = '0;
        op_rw[2] = 1'b1; op_addr[2] = base_a + 3; op_data[2] = pattern_for_addr(base_a + 3) ^ 32'hABCD_0002;
        op_rw[3] = 1'b0; op_addr[3] = base_a + 3; op_data[3] = '0;
        op_rw[4] = 1'b0; op_addr[4] = base_b + 1; op_data[4] = '0;
        op_rw[5] = 1'b1; op_addr[5] = base_b + 2; op_data[5] = pattern_for_addr(base_b + 2) ^ 32'hABCD_0003;
        op_rw[6] = 1'b0; op_addr[6] = base_b + 2; op_data[6] = '0;
        op_rw[7] = 1'b0; op_addr[7] = base_a;     op_data[7] = '0;

        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;

        cpu_req = 1'b1;
        for (int i = 0; i < BackToBackOps; i++) begin
            logic [DataWidth-1:0] sampled_rdata;
            cpu_rw = op_rw[i];
            cpu_addr = op_addr[i];
            cpu_wdata = op_data[i];
            wait_cpu_grant();
            if (op_rw[i]) begin
                wait_cpu_request_done();
                store_trans(op_data[i], op_addr[i]);
            end else begin
                sampled_rdata = cpu_rdata;
                wait_cpu_request_done();
                verify_integrity(op_addr[i], sampled_rdata, "BACK_TO_BACK_REQUESTS");
            end
        end
        cpu_req = 1'b0;
        cpu_rw = 1'b0;
        cpu_addr = '0;
        cpu_wdata = '0;

        assert_mem_delta(reads_before, writes_before, 2 * BlockWords, 0, "BACK_TO_BACK_REQUESTS");
    endtask

    task automatic reset_invalidates_cache();
        int base_addr;
        int reads_before;
        int writes_before;

        base_addr = random_block_base();
        read_req(base_addr + 2, "RESET_INVALIDATES_CACHE_FILL");

        apply_reset();
        reads_before = mem_read_beat_count;
        writes_before = mem_write_beat_count;
        read_req(base_addr + 2, "RESET_INVALIDATES_CACHE");
        assert_mem_delta(reads_before, writes_before, BlockWords, 0, "RESET_INVALIDATES_CACHE");
    endtask

    task automatic random_stress_with_scoreboard(int iterations = RandomOps);
        int set_idx;
        int tag_idx;
        int addr;
        int max_tag_idx;

        max_tag_idx = (MemWords / SetStrideWords) - 1;
        for (int i = 0; i < iterations; i++) begin
            set_idx = $urandom_range(0, CacheSets - 1);
            tag_idx = $urandom_range(0, max_tag_idx);
            addr = set_idx * BlockWords + tag_idx * SetStrideWords + $urandom_range(0, BlockWords - 1);
            if ($urandom_range(0, 99) < 50) begin
                write_req($urandom(), addr);
            end else begin
                read_req(addr, "RANDOM_STRESS_WITH_SCOREBOARD");
            end
        end
    endtask

    // Clock generation
    initial begin
        clk = 1'b0;
        forever #0.5 clk = ~clk;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_read_beat_count <= 0;
            mem_write_beat_count <= 0;
        end else if (mem_req && mem_gnt) begin
            if (mem_rw) begin
                mem_write_beat_count <= mem_write_beat_count + 1;
            end else begin
                mem_read_beat_count <= mem_read_beat_count + 1;
            end
        end
    end

    // Stimuli generation
    initial begin
        // Start simulation
        #10 $display("[TESTBENCH] Simulation START");

        prepare_test("COLD_READ_MISS");
        cold_read_miss(4, random_block_base(4));
        $display("[TESTBENCH] Ended COLD_READ_MISS.");

        prepare_test("WRITE_MISS_READ_HIT");
        write_miss_read_hit_same_word(4, random_block_base(4));
        $display("[TESTBENCH] Ended WRITE_MISS_READ_HIT.");

        prepare_test("SAME_LINE_DIFFERENT_OFFSETS");
        same_line_different_offsets(8, random_block_base(2));
        $display("[TESTBENCH] Ended SAME_LINE_DIFFERENT_OFFSETS.");

        prepare_test("FULL_LINE_FILL_INTEGRITY");
        full_line_fill_integrity();
        $display("[TESTBENCH] Ended FULL_LINE_FILL_INTEGRITY.");

        prepare_test("WRITE_HIT_PRESERVES_OTHER_WORDS");
        write_hit_preserves_other_words();
        $display("[TESTBENCH] Ended WRITE_HIT_PRESERVES_OTHER_WORDS.");

        prepare_test("SAME_SET_CONFLICT");
        same_set_conflict();
        $display("[TESTBENCH] Ended SAME_SET_CONFLICT.");

        prepare_test("CLEAN_EVICTION_NO_WRITEBACK");
        clean_eviction_no_writeback();
        $display("[TESTBENCH] Ended CLEAN_EVICTION_NO_WRITEBACK.");

        prepare_test("DIRTY_EVICTION_WRITEBACK");
        dirty_eviction_writeback();
        $display("[TESTBENCH] Ended DIRTY_EVICTION_WRITEBACK.");

        prepare_test("DIRTY_BOTH_WAYS");
        dirty_both_ways();
        $display("[TESTBENCH] Ended DIRTY_BOTH_WAYS.");

        prepare_test("BACK_TO_BACK_REQUESTS");
        back_to_back_requests();
        $display("[TESTBENCH] Ended BACK_TO_BACK_REQUESTS.");

        prepare_test("RESET_INVALIDATES_CACHE");
        reset_invalidates_cache();
        $display("[TESTBENCH] Ended RESET_INVALIDATES_CACHE.");

        prepare_test("RANDOM_STRESS_WITH_SCOREBOARD");
        random_stress_with_scoreboard();
        $display("[TESTBENCH] Ended RANDOM_STRESS_WITH_SCOREBOARD.");

        // End simulation after some clock cycles
        #10 $display("[TESTBENCH] Simulation FINISH all tests completed.");
        $finish;
    end

    // Waveform generation (VCD)
    initial begin
        $dumpfile("dump.vcd");
        $dumpvars(0, tb_cache);
    end

endmodule
