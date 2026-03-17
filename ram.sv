module ram #(
    parameter int DataWidth = 32,
    parameter int NPos = 1024,
    localparam int AddrWidth = $clog2(NPos)
) (
    input  logic                 clk_i,
    input  logic [AddrWidth-1:0] a_i,
    input  logic                 we_i,
    input  logic [DataWidth-1:0] wd_i,
    output logic [DataWidth-1:0] rd_o
);

    logic [DataWidth-1:0] mem[NPos] = '{default: 0};

    always_ff @(posedge clk_i) begin
        if (we_i) begin
            mem[a_i] <= wd_i;
        end
    end

    always_comb begin
        rd_o = mem[a_i];
    end

endmodule
