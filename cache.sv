module cache #(
        // Cache address width
        parameter int AddrWidth = 32,
        // Cache word width
        parameter int DataWidth = 32,
        // Total cache size (bytes)
        parameter int CacheSize = 1024,
        // Cache block size (bytes per cache block)
        parameter int BlockSize = 64,
        // Number of DataWidth-bit words in a cache block
        localparam int BlockWords = BlockSize / (DataWidth >> 3),
        // Number of bits needed to address BlockWords DataWidth-bit words in a cache block
        localparam int BlockWidth = $clog2(BlockWords),
        // Associativity (ways)
        parameter int CacheWays = 2,
        // Number of bits needed to select a way
        localparam int WayWidth = (CacheWays > 1) ? $clog2(CacheWays) : 1,
        // Number of cache sets
        localparam int CacheSets = CacheSize / (BlockSize * CacheWays),
        // Index width
        localparam int IndexWidth = $clog2(CacheSets),
        // Tag width
        localparam int TagWidth = AddrWidth - IndexWidth - BlockWidth
    ) (
        // Clock and reset
        input logic clk_i,
        input logic rst_ni,
        // Processor interface
        input logic cpu_req_i,
        output logic cpu_gnt_o,
        input logic cpu_rw_i,
        input logic [AddrWidth-1:0] cpu_addr_i,
        input logic [DataWidth-1:0] cpu_wdata_i,
        output logic [DataWidth-1:0] cpu_rdata_o,
        // Memory interface
        output logic mem_req_o,
        input logic mem_gnt_i,
        output logic mem_rw_o,
        output logic [AddrWidth-1:0] mem_addr_o,
        output logic [DataWidth-1:0] mem_wdata_o,
        input logic [DataWidth-1:0] mem_rdata_i
    );

    generate
        if (DataWidth <= 0 || (DataWidth % 8) != 0) begin
            initial begin
                $error("DataWidth must be a positive multiple of 8, got %0d", DataWidth);
                $finish;
            end
        end
        if (BlockSize <= 0 || (BlockSize % (DataWidth >> 3)) != 0) begin
            initial begin
                $error("BlockSize must be a positive multiple of the word size, got %0d", BlockSize);
                $finish;
            end
        end
        if (CacheWays <= 0 || (CacheWays & (CacheWays - 1)) != 0) begin
            initial begin
                $error("CacheWays must be a power of 2, got %0d", CacheWays);
                $finish;
            end
        end
        if (CacheSize <= 0 || (CacheSize % (BlockSize * CacheWays)) != 0) begin
            initial begin
                $error("CacheSize must be a positive multiple of BlockSize*CacheWays, got %0d", CacheSize);
                $finish;
            end
        end
        if (BlockWords <= 0 || (BlockWords & (BlockWords - 1)) != 0) begin
            initial begin
                $error("BlockWords must be a power of 2, got %0d", BlockWords);
                $finish;
            end
        end
        if (CacheSets <= 0 || (CacheSets & (CacheSets - 1)) != 0) begin
            initial begin
                $error("CacheSets must be a power of 2, got %0d", CacheSets);
                $finish;
            end
        end
    endgenerate

    logic [CacheWays-1:0][BlockWords-1:0] we;
    logic [CacheWays-1:0][BlockWords-1:0][DataWidth-1:0] wdata, rdata;
    logic [CacheWays-1:0][TagWidth-1:0] wtag, rtag;
    logic [CacheWays-1:0] wvalid, rvalid;
    logic [CacheWays-1:0] wdirty, rdirty;
    logic [CacheWays-1:0] hit;
    logic [9:0] lfsr; // 10-bit LFSR for random replacement
    typedef enum logic [2:0] {S_IDLE, S_TAG, S_ALLOC, S_WRITE, S_REFILL_WAIT, S_HAND, S_STORE_WAIT} state_cache_t;
    state_cache_t state_cache;
    logic [WayWidth-1:0] rempla_way;
    logic [IndexWidth-1:0] index;
    logic [DataWidth-1:0] data;
    logic [$clog2(BlockWords):0] block_cnt;
    logic [TagWidth-1:0] tag;
    logic [WayWidth-1:0] way;
    logic [WayWidth-1:0] hit_way;
    logic [WayWidth-1:0] invalid_way;
    logic [WayWidth-1:0] next_miss_way;
    logic has_invalid_way;
    logic [BlockWidth-1:0] word;
    logic [AddrWidth-1:0] req_addr_q;
    logic req_rw_q;
    logic [DataWidth-1:0] req_wdata_q;
    logic [AddrWidth-1:0] access_addr;

    //
    // Data memories
    //
    // Banks = CacheWays * BlockWords
    // Data width = DataWidth
    // Elements = CacheSets
    //
    // Tags + flags memories
    //
    // Banks = CacheWays
    // Data width = TagWidth + 1 (valid) + 1 (dirty)
    // Elements = CacheSets
    //
    // Generate all memory banks required for each way
    for (genvar i = 0; i < CacheWays; i++) begin : gen_way_bank
        // Generate all memory banks required for each cache block/line
            for (genvar j = 0; j < BlockWords; j++) begin : gen_block_bank
            // Instantiate single-port RAM memory
            ram #(
            .DataWidth(DataWidth),
            .NPos(CacheSets)
            ) data_mem_i (
            .clk_i(clk_i),
            .rst_ni(rst_ni),
            .a_i(index),
            .we_i(we[i][j]),
            .wd_i(wdata[i][j]),
            .rd_o(rdata[i][j])
            );
            end
        // Instantiate single-port RAM memory
        ram #(
            .DataWidth(TagWidth + 2), // Store tags + valid + dirty bits
            .NPos(CacheSets),
            .EnableReset(1'b1)
        ) tags_mem_i (
            .clk_i(clk_i),
            .rst_ni(rst_ni),
            .a_i(index),
            .we_i(|we[i]),
            .wd_i({wdirty[i], wvalid[i], wtag[i]}),
            .rd_o({rdirty[i], rvalid[i], rtag[i]})
        );
        // Hit detection logic
        assign hit[i] = (rtag[i] == tag) ? rvalid[i] : 1'b0;
    end

    // Determine which way hit occurred in (if any)
    always_comb begin
        hit_way = 0;
        for (int i=0; i<CacheWays; ++i) begin
            if (hit[i]) begin
                hit_way = i;
            end
        end
    end

    // Check for invalid ways for allocation
    // Only replace if no invalid way is available
    // otherwise use the first invalid way found
    always_comb begin
        has_invalid_way = 1'b0;
        invalid_way = '0;
        for (int i=0; i<CacheWays; ++i) begin
            if (!rvalid[i] && !has_invalid_way) begin
                has_invalid_way = 1'b1;
                invalid_way = i;
            end
        end
    end

    assign data = rdata[way][word];

    // Cache controller FSM
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_cache <= S_IDLE;
            block_cnt <= 0;
            mem_req_o <= 1'b0;
            mem_rw_o <= 1'b0;
            cpu_gnt_o <= 1'b0;
            we <= '{default: '{default: 1'b0}};
            wdata <= '{default: '{default: '0}};
            wtag <= '{default: '{default: '0}};
            wvalid <= '0;
            wdirty <= '0;
            rempla_way <= 0;
            req_addr_q <= '0;
            req_rw_q <= 1'b0;
            req_wdata_q <= '0;
            mem_addr_o <= '0;
            mem_wdata_o <= '0;
            cpu_rdata_o <= '0;
        end else begin
            case (state_cache)

                // Wait for CPU request and capture it 
                // in registers to keep stable during multi-cycle operations
                S_IDLE: begin
                    mem_req_o <= 1'b0;
                    we <= '{default: '{default: 1'b0}};
                    if (cpu_req_i) begin
                        req_addr_q <= cpu_addr_i;
                        req_rw_q <= cpu_rw_i;
                        req_wdata_q <= cpu_wdata_i;
                        state_cache <= S_TAG;
                    end
                end

                // Check for hit/miss and handle accordingly
                S_TAG: begin
                    if (|hit) begin
                        state_cache <= S_HAND;
                        cpu_gnt_o <= 1'b1; // Grant CPU after last word of block is allocated
                        cpu_rdata_o <= rdata[way][word]; // Provide data for read hit
                    end else begin
                        block_cnt <= 0;
                        rempla_way <= next_miss_way;
                        // If dirty and no invalid way is available, write back before allocating
                        state_cache <= (!has_invalid_way && rdirty[next_miss_way]) ? S_WRITE : S_ALLOC;
                    end
                end

                // Write form Memory to Cache
                S_ALLOC: begin
                    mem_req_o <= 1'b1; // Request memory for allocation
                    mem_rw_o <= 1'b0;  // Read from memory during allocation
                    we <= '{default: '{default: 1'b0}};
                    if (mem_req_o && mem_gnt_i) begin
                        if (block_cnt == BlockWords - 1) begin
                            block_cnt <= 0;
                            mem_req_o <= 1'b0;
                            mem_addr_o <= {tag, index, {BlockWidth{1'b0}}};
                            state_cache <= S_REFILL_WAIT;
                        end else begin
                            block_cnt <= block_cnt + 1;
                            // Present the next beat address immediately after the current grant.
                            mem_addr_o <= {tag, index, {BlockWidth{1'b0}}} + block_cnt + 1;
                        end
                        we[way][block_cnt] <= 1'b1;
                        wdata[way][block_cnt] <= mem_rdata_i;
                        wtag[way] <= tag;
                        wvalid[way] <= 1'b1;
                        wdirty[way] <= 1'b0;
                    end else begin
                        // Keep the current beat address stable while waiting for memory.
                        mem_addr_o <= {tag, index, {BlockWidth{1'b0}}} + block_cnt;
                    end
                end

                // Wait one cycle so the last refill beat is committed into the data RAM.
                S_REFILL_WAIT: begin
                    mem_req_o <= 1'b0;
                    we <= '{default: '{default: 1'b0}};
                    state_cache <= S_HAND;
                end

                // Write back from Cache to Memory
                S_WRITE: begin
                    mem_req_o <= 1'b1; // Request memory for write-back
                    mem_rw_o <= 1'b1;  // Write to memory during write-back
                    if (mem_req_o && mem_gnt_i) begin
                        if (block_cnt == BlockWords - 1) begin
                            block_cnt <= 0;
                            mem_req_o <= 1'b0;
                            mem_addr_o <= {rtag[way], index, {BlockWidth{1'b0}}};
                            mem_wdata_o <= rdata[way][block_cnt];
                            state_cache <= S_ALLOC;
                        end else begin
                            block_cnt <= block_cnt + 1;
                            // Present the next beat address/data immediately after the current grant.
                            mem_addr_o <= {rtag[way], index, {BlockWidth{1'b0}}} + block_cnt + 1;
                            mem_wdata_o <= rdata[way][block_cnt + 1];
                        end
                    end else begin
                        // Keep the current beat address/data stable while waiting for memory.
                        mem_addr_o <= {rtag[way], index, {BlockWidth{1'b0}}} + block_cnt;
                        mem_wdata_o <= rdata[way][block_cnt];
                    end
                end

                // W/R from Cache to CPU
                S_HAND: begin
                    // Clear write enables after handling CPU request
                    we <= '{default: '{default: 1'b0}};
                    cpu_gnt_o <= 1'b1; // Grant CPU after last word of block is allocated
                    cpu_rdata_o <= rdata[way][word]; // Provide data for read hit
                    if (cpu_req_i && cpu_gnt_o) begin
                        if (req_rw_q) begin // Write hit
                            we[way][word] <= 1'b1;
                            wdata[way][word] <= req_wdata_q;
                            wtag[way] <= tag;
                            wvalid[way] <= 1'b1; // Mark as valid after write
                            wdirty[way] <= 1'b1; // Set dirty bit after write
                            state_cache <= S_STORE_WAIT;
                        end else begin
                            state_cache <= S_IDLE;
                        end
                        cpu_gnt_o <= 1'b0;
                    end
                end

                // Wait one cycle so write-hit updates reach the RAMs with a stable index.
                S_STORE_WAIT: begin
                    we <= '{default: '{default: 1'b0}};
                    state_cache <= S_IDLE;
                end

                default: begin
                    state_cache <= S_IDLE;
                end
            endcase
            
        end
    end

    // Cache Tag Index Way and Block offset extraction
    always_comb begin
        access_addr = (state_cache == S_IDLE) ? cpu_addr_i : req_addr_q;
        index = access_addr[BlockWidth + IndexWidth - 1: BlockWidth];
        tag = access_addr[AddrWidth - 1: BlockWidth + IndexWidth];
        word = access_addr[BlockWidth - 1: 0];
        next_miss_way = has_invalid_way ? invalid_way : ((CacheWays == 1) ? '0 : lfsr[WayWidth-1:0]);
        way = |hit ? hit_way : rempla_way;
    end


    // LFSR for random replacement policy
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            lfsr <= 10'b1111111111;
        end else begin
            lfsr <= {lfsr[8:0], lfsr[9] ^ lfsr[6]};
        end
    end

endmodule
