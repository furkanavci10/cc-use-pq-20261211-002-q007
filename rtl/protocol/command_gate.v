
`include "ledger_codes.vh"

module command_gate (
    input wire clk,
    input wire rst,
    input wire request_valid,
    output wire request_ready,
    input wire [3:0] request_op,
    input wire [1:0] request_bay,
    input wire [7:0] request_tag,
    input wire [15:0] request_session,
    input wire [63:0] request_data,
    input wire invoice_space,
    input wire bypass_allowed,
    input wire urgent_space,
    input wire normal_space,
    input wire [4:0] decision,
    input wire [159:0] decision_data,
    output reg closing,
    output reg queued_close,
    output wire fire,
    output reg well_formed,
    output reg response_valid,
    input wire response_ready,
    output reg [3:0] response_op,
    output reg [1:0] response_bay,
    output reg [7:0] response_tag,
    output reg [4:0] response_status,
    output reg [159:0] response_data
);
    reg session_required;
    reg body_ok;
    reg known;
    wire response_space = !response_valid || response_ready;
    wire close_opcode = request_op == `OP_FINISH || request_op == `OP_CANCEL;
    wire qualified_close = well_formed && close_opcode && decision == `ST_OK;
    wire request_urgent = request_data[0];
    wire queue_space = request_urgent ? urgent_space : normal_space;

    always @* begin
        session_required = 1'b0;
        body_ok = 1'b0;
        known = 1'b1;
        case (request_op)
            `OP_RATE_SET: begin
                body_ok = request_data[63:24] == 0 && request_data[15:0] != 0;
            end
            `OP_START: begin
                session_required = 1'b1;
                body_ok = request_data[63:48] == 0 &&
                          request_data[31:26] == 0 &&
                          request_data[23:0] != 0 && request_data[47:32] != 0;
            end
            `OP_SAMPLE, `OP_RESYNC: begin
                session_required = 1'b1;
                body_ok = request_data[63:48] == 0 && request_data[47:32] != 0;
            end
            `OP_FINISH, `OP_CANCEL: begin
                session_required = 1'b1;
                body_ok = request_data[63:1] == 0;
            end
            `OP_SESSION, `OP_RATE_READ,
            `OP_METER, `OP_CHARGE: begin
                body_ok = request_data == 0;
            end
            `OP_ACCOUNT: begin
                body_ok = request_data <= 2;
            end
            `OP_POLICY: begin
                body_ok = request_data == 0 || (request_data[63] &&
                          request_data[39:16] != 0 && request_data[62:40] != 0);
            end
            `OP_TOTALS: begin
                body_ok = request_bay == 0 && request_data[63:1] == 0;
            end
            `OP_CLEAR: begin
                body_ok = request_bay == 0 && request_data[63:16] == 0;
            end
            `OP_EVENT: begin
                body_ok = request_bay == 0 &&
                          request_data[63:32] == 0 && request_data[31:0] != 0;
            end
            default: begin
                known = 1'b0;
            end
        endcase
        well_formed = known && body_ok &&
                      (session_required ? request_session != 0 : request_session == 0);
    end

    always @* begin
        closing = 1'b0;
        queued_close = 1'b0;
        if (qualified_close) begin
            if (invoice_space && bypass_allowed) begin
                // 真正空闲槽，或无等待凭证时可用同拍弹出信用：凭证直入 spool。
                closing = 1'b1;
            end else if (queue_space) begin
                // 槽位仅由同拍弹出释放且已有等待凭证，或 spool 已满：受理到
                // 并行等待区，把弹出信用让给先到的等待选派。
                queued_close = 1'b1;
            end
        end
    end

    assign request_ready = !rst && response_space &&
                           (!qualified_close || invoice_space || queue_space);
    assign fire = request_valid && request_ready;

    always @(posedge clk) begin
        if (rst) begin
            response_valid <= 1'b0;
            response_op <= 0;
            response_bay <= 0;
            response_tag <= 0;
            response_status <= 0;
            response_data <= 0;
        end else if (fire) begin
            response_valid <= 1'b1;
            response_op <= request_op;
            response_bay <= request_bay;
            response_tag <= request_tag;
            response_status <= queued_close ? `ST_PENDING : decision;
            response_data <= decision_data;
        end else if (response_ready) begin
            response_valid <= 1'b0;
        end
    end
endmodule
