module lpddr5_mc_maintenance_tb;
  import lpddr5_mc_contract_pkg::*;
  import lpddr5_mc_channel_pkg::*;
  logic clk=0,rst_n=0,cold_rst_n=0,reset_maintenance=0,start=0,per_bank=0,temperature_valid=0,sr_request=0;
  logic [4:0] temperature=9,thermal;
  logic [1:0] sr_enter=0,sr_exit=0,external_refresh=0;
  logic request_valid,request_ready=0,request_rank,request_rfm,request_all;
  logic [2:0] request_pair;
  logic [1:0][7:0] allowed;
  logic urgent,fault,recovery_required,extra,effective_per_bank,mr4_request,zq_request,mr4_done=0,zq_done=0;
  logic [31:0] budget,diagnostic;
  lpddr5_mc_profile_t profile,effective;
  lpddr5_mc_event_t event_value;
  logic [1:0][31:0] rank_budget;
  logic [1:0] recovered;
  logic unused_debug;
  assign unused_debug=^{rank_budget,recovered,diagnostic,zq_request,effective};
  lpddr5_mc_maintenance dut(.clk_ck_i(clk),.rst_ni(rst_n),.cold_rst_ni(cold_rst_n),.destructive_reset_i(reset_maintenance),.start_i(start),.profile_i(profile),.per_bank_i(per_bank),
    .pins_idle_i(1'b0),
    .event_i(event_value),.temperature_valid_i(temperature_valid),.temperature_i(temperature),.self_refresh_enter_i(sr_enter),.self_refresh_exit_i(sr_exit),
    .self_refresh_request_i(sr_request),.request_valid_o(request_valid),.request_ready_i(request_ready),.request_rank_o(request_rank),.request_rfm_o(request_rfm),
    .request_all_o(request_all),.request_pair_o(request_pair),.activate_allowed_o(allowed),.urgent_o(urgent),.fault_o(fault),.recovery_required_o(recovery_required),.extra_pending_o(extra),
    .refresh_budget_o(budget),.effective_per_bank_o(effective_per_bank),.effective_profile_o(effective),.mr4_request_o(mr4_request),.zq_request_o(zq_request),.mr4_done_i(mr4_done),.zq_done_i(zq_done),
    .thermal_o(thermal),.diagnostic_o(diagnostic),.external_refresh_i(external_refresh),.external_refresh_age_i({32'd1,32'd1}),.rank_refresh_budget_o(rank_budget),.external_refresh_recovered_o(recovered));
  task automatic tick; #1; clk=1; #1; clk=0; #1; endtask
  task automatic reset;
    cold_rst_n=0; rst_n=0; tick(); cold_rst_n=1; rst_n=1; event_value='0; sr_enter=0; sr_exit=0; external_refresh=0;sr_request=0; temperature_valid=0;
    per_bank=0; request_ready=0; start=1; mr4_done=0; zq_done=0; tick(); start=0;
  endtask
  task automatic wait_request;
    for(int j=0;j<3200;j++) begin
      #1; if(request_valid) return;
      if(mr4_request) mr4_done=1; else mr4_done=0;
      tick(); assert(!fault) else $fatal(1,"maintenance before request");
    end
    $fatal(1,"missing maintenance request");
  endtask
  task automatic operational_reset_history;
    logic [63:0] exit_ck,pair_ck;
    logic [31:0] first_fault;
    profile=fixture_profile(0,0,0,0,0,0);profile.ranks=2;reset();
    event_value.row_opened=1;event_value.bank=3;tick();event_value='0;
    sr_enter=3;tick();sr_enter=0;
    exit_ck=dut.ck_q;sr_exit=1;tick();sr_exit=0;
    assert(dut.raa_q[0][3]==1 && dut.self_refresh_q==2 && extra && !fault)
      else $fatal(1,"ordinary self-refresh lost activation or exit obligation");
    // Rank 1 stays asleep. A hotter code creates debt on the active rank.
    repeat(850) tick();
    temperature_valid=1;temperature=13;tick();temperature=0;tick();temperature_valid=0;
    first_fault=diagnostic;
    assert(fault && first_fault[31:28]==4 && thermal==13 && dut.thermal_debt_q==1
      && dut.last_refresh_q[0]==exit_ck && dut.pending_q)
      else $fatal(1,"maintenance history not established");
    rst_n=0;tick();rst_n=1;
    repeat(5) begin
      tick();
      assert(cold_rst_n && recovery_required && fault && diagnostic==first_fault && thermal==13
        && effective.dram_ck_trcd==profile.dram_ck_trcd+2 && dut.thermal_debt_q==1
        && dut.raa_q[0][3]==1 && dut.self_refresh_q==2 && extra && dut.pending_q
        && dut.last_refresh_q[0]==exit_ck && !request_valid && allowed==0)
        else $fatal(1,"operational reset erased maintenance history before confirmation");
    end
    reset_maintenance=1;tick();reset_maintenance=0;
    assert(!recovery_required && !fault && diagnostic==first_fault && thermal==9 && dut.thermal_debt_q==0
      && dut.raa_q[0][3]==0 && dut.self_refresh_q==0 && !extra && !dut.pending_q
      && dut.last_refresh_q[0]==dut.ck_q && !request_valid)
      else $fatal(1,"confirmed recovery did not clear volatile history and retain diagnostic");

    // A healthy, stalled REFpb round must also stop on reset. A spurious
    // start or READY while waiting for confirmation cannot drain the pair.
    profile.ranks=1;reset();per_bank=1;wait_request();
    assert(!fault && !request_all && request_pair==0 && diagnostic==0)
      else $fatal(1,"cold startup or initial REFpb");
    pair_ck=dut.ck_q;request_ready=1;tick();request_ready=0;wait_request();
    assert(request_pair==1 && dut.last_pair_q[0]==pair_ck && pair_ck!=0)
      else $fatal(1,"REFpb progress not established");
    rst_n=0;tick();rst_n=1;start=1;request_ready=1;
    repeat(5) begin
      tick();
      assert(recovery_required && !request_valid && !mr4_request && !zq_request && allowed==0 && !fault
        && dut.pending_q && dut.next_pair_q[0]==1 && dut.last_pair_q[0]==pair_ck)
        else $fatal(1,"unconfirmed REFpb obligation lost or reissued");
    end
    start=0;request_ready=0;reset_maintenance=1;tick();reset_maintenance=0;
    assert(!recovery_required && !dut.pending_q && dut.next_pair_q[0]==0 && dut.last_pair_q[0]==dut.ck_q)
      else $fatal(1,"confirmed recovery kept prior REFpb state");
    start=1;tick();start=0;
    assert(allowed[0]=='1 && !fault && !request_valid && budget>3000)
      else $fatal(1,"fresh service after confirmed recovery");
    $display("MAINTENANCE_RESET_PASS warm_fault=1 warm_pending=1 confirmed=2 cold=1");
  endtask
  task automatic normal_poll_cadence;
    // The benchmark's complete REF/MR4 admission fits within 300 CK,
    // including the latest legal BL16 return and WCK handback. Starting
    // earlier repeatedly pulls REF in and consumes extra payload windows.
    profile=fixture_profile(0,0,0,1,0,0);profile.ranks=1;reset();
    for(int elapsed=0;elapsed<2700;elapsed++) begin
      assert(!mr4_request && !zq_request && !request_valid && !fault)
        else $fatal(1,"normal periodic service reserved over 300 CK elapsed=%0d",elapsed);
      tick();
    end
    for(int elapsed=2700;elapsed<3000;elapsed++) begin
      if(mr4_request && zq_request) break;
      tick();
    end
    assert(mr4_request && zq_request && !fault) else $fatal(1,"normal polling never became due");
    $display("PASS normal polling cadence: bounded complete service reserve without premature REF pull-in");
  endtask
  task automatic normal_refresh_command_deadline;
    int issue_reserve,elapsed;
    // Keep polling freshly discharged to isolate the retention scheduler.
    // Its timestamp moves at REF issue; this rank's post-REF recovery does
    // not belong in the lead needed to meet that command deadline.
    profile=fixture_profile(0,0,0,1,0,0);profile.ranks=1;reset();
    issue_reserve=int'(maintenance_admission_budget(profile,0))-int'(profile.dram_ck_trfc_ab);
    mr4_done=1;zq_done=1;
    // reset() returns one CK after the start timestamp was captured.
    for(elapsed=1;elapsed<3124-issue_reserve;elapsed++) begin
      assert(!urgent && !request_valid && !fault)
        else $fatal(1,"normal REF charged post-command recovery elapsed=%0d issue_reserve=%0d",elapsed,issue_reserve);
      tick();
    end
    // A real backend may use the remaining lead to drain traffic/close rows.
    // Merely making a request does not discharge retention.
    while(elapsed<3124) begin
      tick();elapsed++;
      assert(!fault) else $fatal(1,"REF deadline fault before command deadline");
    end
    assert(request_valid && budget==0) else $fatal(1,"REF request did not retain its actual issue deadline");
    request_ready=1;tick();request_ready=0;
    assert(!fault && budget>3000) else $fatal(1,"on-deadline REF did not discharge retention");
    $display("PASS normal REF command deadline: issue reserve=%0d, actual command at CK3124",issue_reserve);
  endtask
  task automatic rfm_poll_preemption;
    profile=fixture_profile(0,0,0,1,0,0);profile.ranks=1;reset();
    repeat(2400) tick();
    // This fixture's mandatory RFM maximum is 64. Select an RFM just
    // before the enlarged lead becomes due, so it cannot become a REF.
    repeat(63) begin event_value.row_opened=1;event_value.bank=0;tick();end
    event_value='0;tick();
    assert(request_valid && request_rfm && mr4_request && zq_request && !fault)
      else $fatal(1,"selected RFM did not reserve its preemption before polling");
    request_ready=1;tick();request_ready=0;tick();
    assert(request_valid && !request_rfm && request_all)
      else $fatal(1,"RFM preemption did not retain the following REF group");
    request_ready=1;tick();request_ready=0;
    repeat(40) begin
      tick();assert(mr4_request && zq_request && !request_valid && !fault)
        else $fatal(1,"early polling retracted after RFM debt was discharged");
    end
    mr4_done=1;zq_done=1;tick();mr4_done=0;zq_done=0;tick();
    assert(!mr4_request && !zq_request && !fault) else $fatal(1,"early polling did not retire on done");
    $display("PASS RFM preemption: preceding selected RFM, shared REF and stable early MR4/ZQ until done");
  endtask
  task automatic coalesced_poll_case(input int ranks);
    int visits[2];
    profile.ranks=2'(ranks);reset();
    for(int round_index=0;round_index<2;round_index++) begin
      visits[0]=0;visits[1]=0;
      for(int c=0;c<3000;c++) begin
        if(mr4_request && zq_request) break;
        tick();assert(!fault) else $fatal(1,"coalesced poll admission fault");
      end
      assert(mr4_request && zq_request) else $fatal(1,"missing due periodic sweep");
      for(int rank_index=0;rank_index<ranks;rank_index++) begin
        for(int c=0;c<8;c++) begin
          if(request_valid) break;
          tick();
        end
        assert(request_valid && request_all && !request_rfm && int'(request_rank)<ranks)
          else $fatal(1,"due periodic sweep did not share a REF drain ranks=%0d round=%0d",ranks,round_index);
        visits[int'(request_rank)]++;
        request_ready=1;tick();request_ready=0;
      end
      assert(visits[0]==1 && visits[1]==ranks-1) else $fatal(1,"coalesced REF rank membership");
      // Refresh already discharged the group. A pending ZQ request and
      // the MR4 done edge must not repeatedly pull in another REF round.
      mr4_done=1;tick();mr4_done=0;
      repeat(40) begin tick();assert(!request_valid && !urgent && !fault) else $fatal(1,"duplicate coalesced REF");end
      zq_done=1;tick();zq_done=0;tick();
      assert(!mr4_request && !zq_request && !request_valid && !fault) else $fatal(1,"coalesced sweep retirement");
    end
    $display("PASS coalesced periodic drain ranks=%0d: two REF/MR4/ZQ rounds, exact membership and no duplicate pull-in",ranks);
  endtask
  initial begin
    logic held_rank,held_rfm,held_all;
    logic [2:0] held_pair;
    profile=fixture_profile(0,0,0,0,0,0); profile.ranks=1; event_value='0;
    operational_reset_history();
    normal_poll_cadence();
    normal_refresh_command_deadline();
    rfm_poll_preemption();
    profile=fixture_profile(0,0,0,0,0,0);
    for(int ranks=1;ranks<=2;ranks++) coalesced_poll_case(ranks);
    profile.ranks=1;
    reset(); assert(allowed[1]==0) else $fatal(1,"inactive rank");
    // Counter saturation cannot be cleared by an ordinary self-refresh cycle.
    repeat(64) begin event_value.row_opened=1; event_value.bank=0; tick(); end
    event_value='0; assert(!allowed[0][0] && urgent && !fault) else $fatal(1,"paired RAA maximum");
    wait_request(); assert(request_rank==0 && request_rfm && request_all) else $fatal(1,"mandatory RFM request");
    request_ready=1; tick(); request_ready=0; tick();
    assert(allowed[0][0] && !fault) else $fatal(1,"RFM decrement");
    reset(); per_bank=1; wait_request();
    for(int p=0;p<8;p++) begin
      wait_request();
      assert(request_rank==0 && !request_rfm && !request_all && request_pair==3'(p)) else $fatal(1,"REFpb sequence");
      held_rank=request_rank; held_rfm=request_rfm; held_all=request_all; held_pair=request_pair;
      repeat(3) begin tick(); assert(request_valid && {request_rank,request_rfm,request_all,request_pair}=={held_rank,held_rfm,held_all,held_pair}) else $fatal(1,"unstable maintenance request"); end
      request_ready=1; tick(); request_ready=0;
      if(p<7) assert(budget<3000) else $fatal(1,"partial REFpb round discharged periodic obligation");
    end
    assert(budget>3000 && !fault) else $fatal(1,"full REFpb round");
    // Both ranks retain pair order, but neither rank monopolizes the round.
    profile.ranks=2;reset();per_bank=1;
    for(int p=0;p<8;p++) for(int r=0;r<2;r++) begin
      wait_request();
      assert(effective_per_bank && request_rank==1'(r) && request_pair==3'(p) && !request_all)
        else $fatal(1,"REFpb rank interleave/order");
      request_ready=1;tick();request_ready=0;
    end
    // At 781 CK the minimal pair round fits, but drain plus MR4 service
    // does not. Admission must use the same complete reserve as the channel.
    for(int code_value=12;code_value<=15;code_value++) begin
      reset();per_bank=1;temperature=5'(code_value);temperature_valid=1;tick();temperature_valid=0;
      assert(!effective_per_bank) else $fatal(1,"infeasible hot REFpb round admitted code=%0d",code_value);
      wait_request();assert(request_all && !request_rfm) else $fatal(1,"hot all-bank fallback");
    end
    // A PHY refresh can leave rank deadlines far apart. All-bank service
    // must pull the other populated rank into the same periodic round;
    // otherwise overlapping recovery windows can starve exclusive MR4.
    reset();repeat(500) tick();external_refresh=2;tick();external_refresh=0;
    wait_request();assert(request_rank==0 && request_all) else $fatal(1,"skewed round first rank");
    request_ready=1;tick();request_ready=0;
    repeat(8) begin tick();if(request_valid) break;end
    assert(request_valid && request_rank==1 && request_all && !request_rfm)
      else $fatal(1,"staggered all-bank refresh failed to group ranks");
    request_ready=1;tick();request_ready=0;tick();assert(!urgent && !fault) else $fatal(1,"grouped round settlement");
    profile.ranks=1;
    // SR hold suspends external retention. Exit requires a separate extra REF.
    reset(); sr_enter=1; tick(); sr_enter=0; repeat(4000) tick();
    assert(!fault && !allowed[0][0]) else $fatal(1,"long self-refresh retention");
    sr_exit=1; tick(); sr_exit=0; assert(extra && budget>3000) else $fatal(1,"SRX obligation");
    sr_request=1; wait_request(); assert(request_all && !request_rfm) else $fatal(1,"extra REF");
    request_ready=1; tick(); request_ready=0; sr_request=0; tick(); assert(!extra && !fault) else $fatal(1,"extra refresh settlement");
    temperature_valid=1; temperature=13; tick(); temperature_valid=0;
    assert(thermal==13 && effective.dram_ck_trcd==profile.dram_ck_trcd+2 && effective.dram_ck_trc==profile.dram_ck_trc+3) else $fatal(1,"thermal timing derating");
    temperature_valid=1; temperature=0; tick(); temperature_valid=0;
    assert(fault) else $fatal(1,"reserved temperature");
    reset_maintenance=1; tick(); reset_maintenance=0; tick(); assert(!fault && thermal==9 && !urgent && !extra) else $fatal(1,"volatile recovery state");
    reset(); repeat(3010) tick();
    assert(fault && diagnostic[31:28]==5) else $fatal(1,"missed MR4 watchdog diagnostic");
    reset(); repeat(3200) begin mr4_done=mr4_request; tick(); end
    assert(fault && diagnostic[31:28]==3) else $fatal(1,"missed retention deadline");
    // Repeated valid temperature samples cannot postpone an overdue
    // thermal drain indefinitely.
    reset(); repeat(1000) tick(); temperature=15; temperature_valid=1;
    repeat(1000) tick(); temperature_valid=0;
    assert(fault && diagnostic[31:28]==3) else $fatal(1,"thermal debt resampling extended deadline");
    held_pair=diagnostic[2:0]; reset_maintenance=1; tick(); reset_maintenance=0; tick();
    assert(!fault && diagnostic[2:0]==held_pair && diagnostic!=0) else $fatal(1,"retained first fault diagnostic");
    $display("PASS maintenance: paired RAA/RFM, REFpb full rounds, stable requests, long SR/SRX extra REF, thermal derating/invalidity, retention fault and destructive recovery"); $finish;
  end
endmodule
