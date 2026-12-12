# 使用 VCD 的最终同拍值，在每个时钟上升沿检查公开总线。
#
# 时序：段 T 的单 bit token（含 clk）在 #T 头部即可见，多 bit 总线在 #T'
# 头部才完整落盘。因此上升沿评估整体延后一个边界：post 取本段完整沿后状态，
# prior 取沿前状态，两者所有信号均已稳定。
#
# 软件账单 FIFO 记账：
#   弹出  ：invoice_valid && invoice_ready 握手，删队首、handed++。
#   旁路压：受理关账且 response_status=0，凭证本拍直入可见槽。
#   等待选派：受理关账且 response_status=10011(ST_PENDING) 先进等待集合；
#             之后某拍无旁路压入，但呈现头部相对沿前变化且仍 valid，即一张
#             等待凭证被选派补入，凭证以总线实际呈现数据为准。
function fail(message) {
    print "VCD failed at " time ": " message > "/dev/stderr"
    failed = 1
    exit 1
}

function val(name) {
    return (name in value && value[name] != "") ? value[name] : "0"
}

function snapshot(dst,    k) {
    for (k in names)
        dst[k] = val(k)
    for (k in response)
        dst[k] = val(k)
}

function edge(    received, accepted, closed, key, head_expect, bypass, is_pending, head_changed) {
    received = prior["invoice_valid"] == "1" && prior["invoice_ready"] == "1"
    accepted = prior["request_valid"] == "1" && prior["request_ready"] == "1"
    closed = post["response_op"] == "100" || post["response_op"] == "101"
    head_changed = (prior["invoice_data"] != post["invoice_data"])
    edges++

    if (prior["rst"] == "1") {
        head = tail = 0
        occ = 0
        queued = promoted_index = 0
        delete fifo
        delete pending_seen
        delete promoted_seen
        if (post["invoice_valid"] != "0" || post["response_valid"] != "0")
            fail("reset did not discard both outputs")
        return
    }

    if (prior["invoice_valid"] == "1" && prior["invoice_ready"] == "0" &&
        (prior["invoice_data"] != post["invoice_data"] || post["invoice_valid"] != "1"))
        fail("held invoice changed")
    if (prior["response_valid"] == "1" && prior["response_ready"] == "0") {
        if (accepted)
            fail("accepted a request without response space")
        for (key in response)
            if (post[key] != prior[key])
                fail("held response field changed: " key)
    }

    if (received) {
        if (head == tail || fifo[head] != prior["invoice_data"])
            fail("delivered invoice does not match the posted head")
        delete fifo[head++]
        occ--
        handed++
    }

    bypass = 0
    if (accepted) {
        if (post["response_valid"] != "1" ||
            prior["request_tag"] != post["response_tag"] ||
            prior["request_bay"] != post["response_bay"])
            fail("command response was absent or attributed to another command")
        if (closed) {
            # ST_PENDING=19 -> 二进制 10011；ST_OK -> 0。
            is_pending = (post["response_status"] == "10011")
            if (is_pending) {
                # 受理进入应急/普通等待区，可见账单槽本拍不增长。同拍弹出若
                # 发生，弹出信用用于此前已在等待的凭证选派（在下方选派块记账），
                # 本张新受理凭证仍只入等待集合、不直接交账。
                queued++
                queued_total++
                pending_seen[post["response_data"]] = 1
            } else if (post["response_status"] == "0") {
                # 旁路关账：凭证本拍直入可见账单槽。
                fifo[tail++] = post["response_data"]
                occ++
                posted++
                bypass = 1
                if (received)
                    exchange++
            }
        }
    }

    # 等待区选派判据：软件 FIFO 的占用 occ 只统计旁路压入与握手弹出。当本拍
    # 弹出后纯旁路模型已空（occ 归零）而 DUT 仍呈现 valid，或模型本就为空、
    # 无弹出而 DUT 变为 valid，且尚有已受理未选派的等待凭证时，呈现的凭证
    # 必然来自等待区选派，按总线实际呈现数据补记并核对其身份。
    if (!bypass && (queued > promoted_index) && post["invoice_valid"] == "1" &&
        ((received && occ == 0) || (!received && head == tail && head_changed))) {
        if (!(post["invoice_data"] in pending_seen))
            fail("promoted voucher was never accepted into a waiting area")
        if (post["invoice_data"] in promoted_seen)
            fail("waiting voucher promoted twice")
        promoted_seen[post["invoice_data"]] = 1
        fifo[tail++] = post["invoice_data"]
        promoted_index++
        occ++
        posted++
        if (received)
            exchange++
    }

    if (occ > 4)
        fail("occupancy exceeded four")
    if (occ > peak)
        peak = occ
    if ((occ != 0 && post["invoice_valid"] != "1") ||
        (occ == 0 && post["invoice_valid"] != "0"))
        fail("invoice valid does not match visible occupancy")
    head_expect = (tail == head ? "0" : fifo[head])
    if (post["invoice_data"] != head_expect)
        fail("presented invoice differs from settled head")
}

BEGIN {
    split("clk rst request_ready request_valid request_op request_tag request_bay invoice_valid invoice_ready invoice_data", wanted, " ")
    for (i in wanted)
        names[wanted[i]] = 1
    split("response_valid response_ready response_op response_tag response_bay response_status response_data", response_names, " ")
    for (i in response_names) {
        names[response_names[i]] = 1
        if (response_names[i] != "response_ready")
            response[response_names[i]] = 1
    }
    edges = posted = queued = queued_total = handed = exchange = peak = 0
    head = tail = occ = promoted_index = 0
    have_boundary = 0
    have_rise = 0
}
$1 == "$var" && $5 in names { id[$4] = $5; seen[$5] = 1; next }
/^#/ {
    # 段 T 的 token 在 #T 头部之后解析，到下一段头部 value[] 才完整等于 T 的
    # 沿后状态。rise_pre 保存上升沿段 T_prev（沿前）的完整快照。
    if (started) {
        if (have_rise) {
            snapshot(post)
            for (k in names) prior[k] = rise_pre[k]
            for (k in response) prior[k] = rise_pre[k]
            edge()
            have_rise = 0
        }
        if (have_boundary && boundary["clk"] == "0" && val("clk") == "1") {
            for (k in names) rise_pre[k] = boundary[k]
            for (k in response) rise_pre[k] = boundary[k]
            have_rise = 1
        }
        snapshot(boundary)
        have_boundary = 1
    }
    time = substr($0, 2)
    started = 1
    next
}
/^b/ && $2 in id {
    value[id[$2]] = substr($1, 2)
    next
}
/^[01xz]/ {
    token = substr($1, 2)
    if (token in id)
        value[id[token]] = substr($1, 1, 1)
}
END {
    if (failed)
        exit 1
    for (name in names)
        if (!(name in seen))
            fail("missing signal " name)
    # 跨复位累计：每张被受理凭证最终都经真实握手交账，故压入总数（旁路直入
    # 与等待选派）等于握手交账总数；末态可见槽与等待区清空，高水位不超过四；
    # 波形中至少出现一次等待区受理。
    if (head != tail || occ != 0 || queued != promoted_index ||
        posted != handed || queued_total < 1 || exchange < 1 || peak > 4)
        fail("expected transitions or packet counts were missing")
    printf "VCD bus evidence: edges=%d posted=%d queued=%d handed=%d exchange=%d high_water=%d\n", \
           edges, posted, queued_total, handed, exchange, peak
}
