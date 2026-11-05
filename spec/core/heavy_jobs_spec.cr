require "../spec_helper"

private def add_host(id : Int64, name : String) : Nil
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (?, ?, 'remote', 'online')", id, name)
end

private def status(id : Int64) : String
  Hotdish::Jobs.find(id).not_nil!.status
end

private def wait_until(timeout : Time::Span = 2.seconds, &) : Nil
  deadline = Time.instant + timeout
  until yield
    raise "timed out" if Time.instant > deadline
    sleep 5.milliseconds
  end
end

private class Gates
  getter ran = [] of String
  @gates = {} of String => Channel(Nil)

  def job(name : String, host_ids : Array(Int64), kind : String = "backup") : Int64
    gate = @gates[name] = Channel(Nil).new(1)
    Hotdish::Jobs.enqueue(kind, host_id: host_ids.first, actor: "spec", slots: host_ids) do |reporter|
      reporter.check_cancelled!
      ran << name
      gate.receive
    end
  end

  def finish(name : String) : Nil
    @gates[name].send(nil)
  end
end

describe "heavy job slots" do
  it "runs at most the set number of heavy jobs per server and starts the rest in order" do
    Hotdish::Settings.set("jobs.heavy_per_host", "2")
    gates = Gates.new
    a = gates.job("a", [1_i64])
    b = gates.job("b", [1_i64])
    c = gates.job("c", [1_i64])
    d = gates.job("d", [1_i64])
    wait_until { gates.ran.size == 2 }
    status(a).should eq("running")
    status(b).should eq("running")
    status(c).should eq("waiting")
    status(d).should eq("waiting")
    Hotdish::Jobs::Slots.place(c).not_nil!.words.should eq("waiting, 1st in line on local")
    Hotdish::Jobs::Slots.place(d).not_nil!.words.should eq("waiting, 2nd in line on local")
    Hotdish::Jobs.find(c).not_nil!.started_at.should be_nil
    gates.finish("b")
    wait_until { gates.ran.size == 3 }
    gates.ran.should eq(["a", "b", "c"])
    status(d).should eq("waiting")
    Hotdish::Jobs::Slots.place(d).not_nil!.position.should eq(1)
    gates.finish("a")
    gates.finish("c")
    gates.finish("d")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
    gates.ran.should eq(["a", "b", "c", "d"])
    [a, b, c, d].map { |id| status(id) }.uniq.should eq(["succeeded"])
  end

  it "keeps each server's line separate and leaves light jobs alone" do
    add_host(2_i64, "rack")
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    gates = Gates.new
    gates.job("a", [1_i64])
    b = gates.job("b", [1_i64])
    other = gates.job("other", [2_i64])
    light = Hotdish::Jobs.enqueue("vm.start", host_id: 1_i64, actor: "spec") { |_| }
    wait_until { gates.ran.size == 2 }
    status(b).should eq("waiting")
    status(other).should eq("running")
    wait_until { status(light) == "succeeded" }
    gates.finish("a")
    gates.finish("other")
    gates.finish("b")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
  end

  it "counts a move against both servers" do
    add_host(2_i64, "rack")
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    gates = Gates.new
    move = gates.job("move", [1_i64, 2_i64], "vm.move")
    wait_until { gates.ran.size == 1 }
    on_source = gates.job("source", [1_i64])
    on_target = gates.job("target", [2_i64])
    sleep 50.milliseconds
    status(on_source).should eq("waiting")
    status(on_target).should eq("waiting")
    Hotdish::Jobs::Slots.place(on_target).not_nil!.words.should eq("waiting, 1st in line on rack")
    gates.finish("move")
    wait_until { gates.ran.size == 3 }
    status(move).should eq("succeeded")
    gates.finish("source")
    gates.finish("target")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
  end

  it "makes a move wait while either server is full and names the one it waits on" do
    add_host(2_i64, "rack")
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    held = SpecSupport.hold_slots(2_i64)
    gates = Gates.new
    move = gates.job("move", [1_i64, 2_i64], "vm.move")
    later = gates.job("later", [1_i64])
    sleep 50.milliseconds
    status(move).should eq("waiting")
    status(later).should eq("waiting")
    Hotdish::Jobs::Slots.place(move).not_nil!.host_name.should eq("rack")
    SpecSupport.free_slots(held)
    wait_until { gates.ran == ["move"] }
    gates.finish("move")
    wait_until { gates.ran == ["move", "later"] }
    gates.finish("later")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
  end

  it "cancels a waiting job without running it and lets the next one go" do
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    gates = Gates.new
    gates.job("a", [1_i64])
    b = gates.job("b", [1_i64])
    c = gates.job("c", [1_i64])
    wait_until { gates.ran.size == 1 }
    Hotdish::Jobs.cancel(b).should be_true
    wait_until { status(b) == "cancelled" }
    Hotdish::Jobs.find(b).not_nil!.log.should contain("cancelled")
    Hotdish::Jobs::Slots.place(c).not_nil!.position.should eq(1)
    gates.finish("a")
    wait_until { gates.ran.size == 2 }
    gates.ran.should eq(["a", "c"])
    gates.finish("c")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
  end

  it "picks waiting jobs back up after a restart, in order" do
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    ran = [] of String
    Hotdish::Jobs::Slots.register("spec.heavy") do |job|
      label = Hash(String, String).from_json(job.params)["label"]
      ->(_reporter : Hotdish::Jobs::DatabaseReporter) { ran << label; nil }
    end
    ids = %w(first second third).map do |label|
      id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, params, actor) VALUES (1, 'spec.heavy', 'waiting', ?, 'josh')", {"label" => label}.to_json).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, 1)", id)
      id
    end
    lost = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (1, 'spec.unknown', 'waiting', 'josh')").last_insert_id
    Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, 1)", lost)
    Hotdish::Jobs::Slots.resume_on_boot.should eq(3)
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
    ran.should eq(["first", "second", "third"])
    ids.map { |id| status(id) }.uniq.should eq(["succeeded"])
    status(lost).should eq("failed")
    Hotdish::Jobs.find(lost).not_nil!.error.to_s.should contain("Start it again")
  ensure
    Hotdish::Jobs::Slots.unregister("spec.heavy")
  end

  it "doesn't hold up shutdown for jobs that are only waiting" do
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    held = SpecSupport.hold_slots(1_i64)
    gates = Gates.new
    gates.job("b", [1_i64])
    wait_until { Hotdish::Jobs.waiting_count == 1 }
    Hotdish::Jobs.wait_for_idle(50.milliseconds, waiting: false).should be_true
    Hotdish::Jobs.wait_for_idle(50.milliseconds).should be_false
    SpecSupport.free_slots(held)
    wait_until { gates.ran.size == 1 }
    gates.finish("b")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
  end

  it "clamps the limit and writes places plainly" do
    Hotdish::Settings.set("jobs.heavy_per_host", "0")
    Hotdish::Jobs::Slots.limit.should eq(1)
    Hotdish::Settings.set("jobs.heavy_per_host", "50")
    Hotdish::Jobs::Slots.limit.should eq(10)
    Hotdish::Settings.set("jobs.heavy_per_host", "")
    Hotdish::Jobs::Slots.limit.should eq(2)
    [1, 2, 3, 4, 11, 12, 13, 21, 22, 101].map { |number| Hotdish::Jobs::Slots.ordinal(number) }.should eq(%w(1st 2nd 3rd 4th 11th 12th 13th 21st 22nd 101st))
  end
end
