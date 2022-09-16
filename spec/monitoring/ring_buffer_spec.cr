require "./support/helpers"

describe Hotdish::Monitoring::RingBuffer do
  it "stores points in order until it is full" do
    ring = Hotdish::Monitoring::RingBuffer.new(5)
    3.times { |index| ring.push(index.to_i64, index.to_f) }
    ring.size.should eq 3
    ring.to_a.should eq [{0_i64, 0.0}, {1_i64, 1.0}, {2_i64, 2.0}]
    ring.first.should eq({0_i64, 0.0})
    ring.last.should eq({2_i64, 2.0})
  end

  it "overwrites the oldest points when it wraps around" do
    ring = Hotdish::Monitoring::RingBuffer.new(5)
    8.times { |index| ring.push(index.to_i64, index * 10.0) }
    ring.size.should eq 5
    ring.to_a.map(&.[0]).should eq [3_i64, 4_i64, 5_i64, 6_i64, 7_i64]
    ring.to_a.map(&.[1]).should eq [30.0, 40.0, 50.0, 60.0, 70.0]
    ring.first.should eq({3_i64, 30.0})
    ring.last.should eq({7_i64, 70.0})
  end

  it "keeps the fixed capacity of one hour at two second resolution" do
    ring = Hotdish::Monitoring::RingBuffer.new
    ring.capacity.should eq 1800
    2000.times { |index| ring.push((index * 2).to_i64, index.to_f) }
    ring.size.should eq 1800
    ring.first.should eq({400_i64, 200.0})
    ring.last.should eq({3998_i64, 1999.0})
  end

  it "answers window queries across the wrap point" do
    ring = Hotdish::Monitoring::RingBuffer.new(5)
    8.times { |index| ring.push((100 + index).to_i64, index.to_f) }
    ring.window(105_i64).map(&.[0]).should eq [105_i64, 106_i64, 107_i64]
    ring.window(104_i64, 106_i64).map(&.[0]).should eq [104_i64, 105_i64, 106_i64]
    ring.window(500_i64).should be_empty
  end

  it "is empty before the first push" do
    ring = Hotdish::Monitoring::RingBuffer.new(3)
    ring.empty?.should be_true
    ring.last.should be_nil
    ring.window(0_i64).should be_empty
  end
end
