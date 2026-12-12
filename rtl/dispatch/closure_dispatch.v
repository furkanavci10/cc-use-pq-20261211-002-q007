`include "ledger_codes.vh"

// Parallel waiting bays for accepted close/cancel vouchers.
//
// A qualified close that cannot immediately enter the four-slot invoice
// spool is accepted here instead of stalling the shared request port.
// Urgent ("emergency berth") and ordinary closures each own an independent
// four-entry FIFO, so a head-of-line wait in one class can never block the
// other class. Every entry already carries its immutable voucher; only the
// selection and the spool handoff happen later.
//
// An entry ages on every new voucher dispatch opportunity, i.e. every cycle
// in which the spool can accept a handoff and at least one entry is waiting.
// A held receiver that offers no spool space consumes no opportunity. The
// oldest urgent entry must be selected by opportunity number two and the
// oldest normal entry by opportunity number four, measured from the cycle in
// which that entry became the earliest qualified request of its class.
module closure_dispatch (
    input wire clk,
    input wire rst,
    input wire accept,
    input wire urgent,
    input wire [159:0] accept_record,
    input wire spool_credit,
    output wire urgent_space,
    output wire normal_space,
    output wire dispatch,
    output wire dispatch_urgent,
    output reg [159:0] dispatch_record,
    output reg [2:0] urgent_occupancy,
    output reg [2:0] normal_occupancy,
    output reg [2:0] urgent_high_water,
    output reg [2:0] normal_high_water,
    output reg [15:0] dispatch_opportunities,
    output reg [15:0] urgent_selected,
    output reg [15:0] normal_selected
);
    localparam [2:0] DEPTH = 3'd4;
    localparam [1:0] URGENT_BOUND = 2'd2;
    localparam [2:0] NORMAL_BOUND = 3'd4;

    reg [159:0] urgent_slots [0:3];
    reg [159:0] normal_slots [0:3];
    reg [1:0] urgent_head;
    reg [1:0] urgent_tail;
    reg [1:0] normal_head;
    reg [1:0] normal_tail;
    reg [1:0] urgent_age;
    reg [2:0] normal_age;

    wire urgent_waiting = urgent_occupancy != 0;
    wire normal_waiting = normal_occupancy != 0;
    wire any_waiting = urgent_waiting || normal_waiting;
    wire urgent_push = accept && urgent;
    wire normal_push = accept && !urgent;

    // 同拍派出本类队首会腾出一项，因此满占用时若本拍正好弹出，仍可压入，
    // 压入后占用不超过深度。
    assign urgent_space = !rst && (urgent_occupancy < DEPTH ||
                                    (dispatch && pick_urgent));
    assign normal_space = !rst && (normal_occupancy < DEPTH ||
                                    (dispatch && !pick_urgent));

    // A dispatch opportunity exists exactly when the spool grants credit and
    // a queued voucher is available to use it. Presented, still-held spool
    // vouchers never create an opportunity.
    wire opportunity = spool_credit && any_waiting;

    // Urgent entries have a two-opportunity horizon, normal entries four.
    // Comparing each class head against its own bound honors both deadlines
    // simultaneously: an urgent head is due once it has aged through one
    // prior opportunity (age >= 1), a normal head after three (age >= 3).
    wire urgent_due = urgent_waiting && urgent_age >= (URGENT_BOUND - 1'b1);
    wire normal_due = normal_waiting && normal_age >= (NORMAL_BOUND - 1'b1);
    wire pick_urgent = urgent_waiting &&
                       (!normal_waiting || urgent_due || !normal_due);
    assign dispatch_urgent = pick_urgent;
    assign dispatch = opportunity;

    function [15:0] bump;
        input [15:0] previous;
        begin
            bump = previous == 16'hffff ? previous : previous + 1'b1;
        end
    endfunction

    always @* begin
        if (pick_urgent) begin
            dispatch_record = urgent_slots[urgent_head];
        end else begin
            dispatch_record = normal_slots[normal_head];
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            urgent_head <= 0;
            urgent_tail <= 0;
            normal_head <= 0;
            normal_tail <= 0;
            urgent_occupancy <= 0;
            normal_occupancy <= 0;
            urgent_high_water <= 0;
            normal_high_water <= 0;
            urgent_age <= 0;
            normal_age <= 0;
            dispatch_opportunities <= 0;
            urgent_selected <= 0;
            normal_selected <= 0;
        end else begin
            if (urgent_push) begin
                urgent_slots[urgent_tail] <= accept_record;
                urgent_tail <= urgent_tail + 1'b1;
            end
            if (normal_push) begin
                normal_slots[normal_tail] <= accept_record;
                normal_tail <= normal_tail + 1'b1;
            end
            if (dispatch) begin
                if (pick_urgent) begin
                    urgent_head <= urgent_head + 1'b1;
                    urgent_selected <= bump(urgent_selected);
                end else begin
                    normal_head <= normal_head + 1'b1;
                    normal_selected <= bump(normal_selected);
                end
                dispatch_opportunities <= bump(dispatch_opportunities);
            end

            // 占用计数必须把同拍压入与派出分别计入，避免同一寄存器上两条
            // 非阻塞赋值互相覆盖（同拍 push+pop 时占用净值应保持不变）。
            urgent_occupancy <= urgent_occupancy +
                (urgent_push ? 3'd1 : 3'd0) -
                ((dispatch && pick_urgent) ? 3'd1 : 3'd0);
            normal_occupancy <= normal_occupancy +
                (normal_push ? 3'd1 : 3'd0) -
                ((dispatch && !pick_urgent) ? 3'd1 : 3'd0);

            // Age of each class head counts dispatch opportunities it has
            // waited through. It resets whenever a new head is exposed.
            if (dispatch && pick_urgent) begin
                urgent_age <= 0;
            end else if (opportunity && urgent_waiting) begin
                urgent_age <= urgent_age + 1'b1;
            end
            if (dispatch && !pick_urgent) begin
                normal_age <= 0;
            end else if (opportunity && normal_waiting) begin
                normal_age <= normal_age + 1'b1;
            end

            if (urgent_push && urgent_occupancy + 1'b1 > urgent_high_water) begin
                urgent_high_water <= urgent_occupancy + 1'b1;
            end
            if (normal_push && normal_occupancy + 1'b1 > normal_high_water) begin
                normal_high_water <= normal_occupancy + 1'b1;
            end
        end
    end
endmodule
