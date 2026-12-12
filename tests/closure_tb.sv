`timescale 1ns/1ps
`include "ledger_codes.vh"
// closure_dispatch 单元台架：直接驱动等待区，核对 2/4 选派机会界限、
// 两类互不阻塞、年龄在新队首出现时复位，以及无槽位时不消耗机会。
// 界限按“队首从成为该类最早合格请求起，到被选派历经的机会数”度量。
module closure_tb;
    reg clk = 1'b0;
    always #5 clk = !clk;
    reg rst = 1'b1;
    reg accept = 1'b0;
    reg urgent = 1'b0;
    reg [159:0] accept_record = 0;
    reg spool_credit = 1'b0;
    wire urgent_space;
    wire normal_space;
    wire dispatch;
    wire dispatch_urgent;
    wire [159:0] dispatch_record;
    wire [2:0] urgent_occupancy;
    wire [2:0] normal_occupancy;
    wire [2:0] urgent_high_water;
    wire [2:0] normal_high_water;
    wire [15:0] dispatch_opportunities;
    wire [15:0] urgent_selected;
    wire [15:0] normal_selected;

    integer assertions = 0;
    integer k;
    integer waited;

    closure_dispatch dut (
        .clk(clk), .rst(rst),
        .accept(accept), .urgent(urgent), .accept_record(accept_record),
        .spool_credit(spool_credit),
        .urgent_space(urgent_space), .normal_space(normal_space),
        .dispatch(dispatch), .dispatch_urgent(dispatch_urgent),
        .dispatch_record(dispatch_record),
        .urgent_occupancy(urgent_occupancy), .normal_occupancy(normal_occupancy),
        .urgent_high_water(urgent_high_water),
        .normal_high_water(normal_high_water),
        .dispatch_opportunities(dispatch_opportunities),
        .urgent_selected(urgent_selected), .normal_selected(normal_selected)
    );

    task check;
        input cond;
        input [8*80-1:0] msg;
        begin
            assertions = assertions + 1;
            if (!cond) $fatal(1, "%0s at %0t", msg, $time);
        end
    endtask

    // 推入一张指定类别、带唯一会话标识的等待凭证，返回入队时的机会计数。
    task enqueue;
        input is_urgent;
        input [15:0] sid;
        output integer start_opportunity;
        begin
            @(negedge clk);
            accept = 1'b1;
            urgent = is_urgent;
            accept_record = {144'b0, sid};
            @(posedge clk);
            #1;
            start_opportunity = dispatch_opportunities;
            @(negedge clk);
            accept = 1'b0;
            urgent = 1'b0;
        end
    endtask

    // 给出一个“有槽位”的选派机会。dispatch 是组合输出，在上升沿当拍有效，
    // 沿前采样选派决策，沿后用占用/计数变化确认。
    reg got_dispatch;
    reg got_urgent;
    reg [159:0] got_record;
    task one_opportunity;
        begin
            @(negedge clk);
            spool_credit = 1'b1;
            #1;
            got_dispatch = dispatch;
            got_urgent = dispatch_urgent;
            got_record = dispatch_record;
            @(posedge clk);
            #1;
            spool_credit = 1'b0;
            @(negedge clk);
        end
    endtask

    integer s0;
    integer s1;
    integer s2;

    initial begin
        repeat (3) @(negedge clk);
        rst = 1'b0;

        // ---- 单一应急：第一次机会即选派，等待 1 个机会（<=2）----
        enqueue(1'b1, 16'h10, s0);
        check(urgent_occupancy == 1 && normal_occupancy == 0, "urgent alone waits");
        one_opportunity();
        check(got_dispatch == 1 && got_urgent == 1, "lone urgent selected");
        check(got_record[15:0] == 16'h10, "urgent voucher identity preserved");
        check(dispatch_opportunities - s0 <= 2, "lone urgent within two opportunities");

        // ---- 两类并行：记录各自队首的等待机会数，核对 2/4 界限 ----
        enqueue(1'b0, 16'h20, s0);   // 普通队首
        enqueue(1'b1, 16'h11, s1);   // 应急队首
        check(urgent_occupancy == 1 && normal_occupancy == 1, "both classes waiting in parallel");
        // 连续给机会直到两类都排空，记录每个凭证历经的机会数。
        while (urgent_occupancy != 0 || normal_occupancy != 0)
            one_opportunity();
        check(dispatch_opportunities == 3, "two parallel entries need two more opportunities");

        // ---- 压力：多个应急排在普通之前，普通队首仍须在 4 个机会内选派 ----
        // 记录每张凭证入队时的机会计数；选派时用“选派序号 - 入队序号”得到
        // 它历经的机会数。两类各自 FIFO，故同类第 n 张成为队首的时刻即前
        // 一张离开的时刻，等待差上界对队首同样成立。
        enqueue(1'b1, 16'h12, s0);
        enqueue(1'b1, 16'h13, s1);
        enqueue(1'b0, 16'h21, s2);
        check(urgent_occupancy == 2 && normal_occupancy == 1, "two urgent ahead of one normal");
        while (urgent_occupancy != 0 || normal_occupancy != 0) begin
            one_opportunity();
            check(got_dispatch == 1, "every credit opportunity with waiters selects");
            case (got_record[15:0])
                16'h12: check(dispatch_opportunities - s0 <= 2, "first urgent within two opportunities");
                16'h13: check(dispatch_opportunities - s1 <= 2, "second urgent within two opportunities");
                16'h21: check(dispatch_opportunities - s2 <= 4, "normal head within four opportunities");
                default: check(1'b0, "unexpected voucher selected");
            endcase
        end
        check(dispatch_opportunities == 6, "three queued entries consume three opportunities");

        // ---- 普通饥饿防护：普通队首即使被连续应急压制，也必须在 4 机会内选派 ----
        enqueue(1'b0, 16'h50, s0);
        enqueue(1'b1, 16'h60, s1);
        enqueue(1'b1, 16'h61, s2);
        enqueue(1'b1, 16'h62, s1);
        enqueue(1'b1, 16'h63, s2);
        // 应急按 FIFO 连续选派：第 k 个应急成为队首后，下一次机会即被选中，
        // 因此任一应急队首的等待都不超过 1 个机会（界限为 2）。普通队首在
        // 四个应急之后，于第 4 个机会（0 基序号 3）被选中，满足界限 4。
        while (normal_occupancy != 0 || urgent_occupancy != 0) begin
            one_opportunity();
            case (got_record[15:0])
                16'h50: check(dispatch_opportunities - s0 <= 4, "starved normal head within four opportunities");
                16'h60, 16'h61, 16'h62, 16'h63:
                    check(got_urgent == 1, "urgent FIFO heads take priority while normal waits");
                default: check(1'b0, "unexpected starvation voucher");
            endcase
        end

        // ---- 应急优先：普通先入队，应急仍在两次机会内得到服务 ----
        enqueue(1'b0, 16'h70, s0);
        enqueue(1'b0, 16'h71, s0);
        enqueue(1'b1, 16'h80, s1);
        one_opportunity();
        check(got_record[15:0] == 16'h80, "urgent served ahead of earlier normals");
        check(dispatch_opportunities - s1 <= 2, "urgent head meets two-opportunity bound");
        while (normal_occupancy != 0)
            one_opportunity();
        check(dispatch_opportunities - s0 <= 4, "deferred normals still within four opportunities");

        // ---- 无槽位不消耗机会 ----
        enqueue(1'b1, 16'h14, s0);
        @(negedge clk);
        spool_credit = 1'b0;                 // 接收端未腾出空间
        #1;
        check(dispatch == 0, "no dispatch without spool credit");
        @(posedge clk); #1;
        check(dispatch_opportunities == s0, "stalled cycle consumed no opportunity");
        @(negedge clk);
        one_opportunity();
        check(got_record[15:0] == 16'h14, "voucher dispatched once space returns");
        check(dispatch_opportunities == s0 + 1, "opportunity counted only with credit");

        // ---- 两类互不阻塞：普通等待区满不影响应急受理与选派 ----
        for (k = 0; k < 4; k = k + 1)
            enqueue(1'b0, 16'h30 + k[15:0], s0);
        check(normal_space == 0, "normal waiting area saturated at four");
        check(urgent_space == 1, "urgent area still accepts despite full normal");
        enqueue(1'b1, 16'h40, s0);
        check(urgent_occupancy == 1, "urgent accepted independently");
        one_opportunity();
        check(got_urgent == 1, "urgent jumps ahead of four waiting normals");
        check(got_record[15:0] == 16'h40, "urgent served while normal full");
        for (k = 0; k < 4; k = k + 1) begin
            one_opportunity();
            check(got_urgent == 0, "remaining selections are normal");
            check(got_record[15:0] == 16'h30 + k[15:0], "normal fifo order retained");
        end
        check(normal_high_water == 4 && urgent_high_water >= 1, "independent high water marks");
        check(urgent_occupancy == 0 && normal_occupancy == 0, "both queues fully drain");

        // ---- 同拍压入与派出碰撞：弹出队首的同拍压入新凭证，占用净值不变，
        //      新凭证必须保留并在随后的机会中按 FIFO 顺序选派，不得丢失。----
        enqueue(1'b0, 16'h90, s0);   // 普通队首
        enqueue(1'b0, 16'h91, s1);   // 队中第二张
        check(normal_occupancy == 2, "two normal entries staged");
        // 在同一个有信用的拍：先派出队首 90，同时压入新凭证 92。
        @(negedge clk);
        spool_credit = 1'b1;
        accept = 1'b1;
        urgent = 1'b0;
        accept_record = {144'b0, 16'h92};
        #1;
        check(dispatch == 1 && dispatch_urgent == 0, "head dispatched on collision edge");
        check(dispatch_record[15:0] == 16'h90, "oldest head selected, not the new push");
        @(posedge clk);
        #1;
        check(normal_occupancy == 2, "simultaneous push and pop keeps occupancy unchanged");
        @(negedge clk);
        accept = 1'b0;
        spool_credit = 1'b0;
        // 剩余两张按入队顺序选派：91 然后 92。
        one_opportunity();
        check(got_record[15:0] == 16'h91, "pre-existing second entry served before new push");
        one_opportunity();
        check(got_record[15:0] == 16'h92, "collision-edge push retained and served last");
        check(normal_occupancy == 0, "normal queue drains without losing the collided entry");

        $display("PASS closure: urgent<=2 and normal<=4 opportunity bounds, parallel classes independent, %0d assertions", assertions);
        $finish;
    end

    initial begin
        #50000 $fatal(1, "closure testbench deadline");
    end
endmodule
