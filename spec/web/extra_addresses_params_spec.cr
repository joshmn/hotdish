require "./support/all"

describe "create params for extra addresses" do
  it "reads counts and specific addresses from a form or json" do
    fields = Hotdish::Web::Params::Fields{"name" => "web01", "extra_ipv4" => "2", "extra_ipv6" => "1", "extra_addresses" => ["10.0.0.9", "2001:db8::9"]}
    params = Hotdish::Web::Params.create(fields)
    params.extra_ipv4.should eq(2)
    params.extra_ipv6.should eq(1)
    params.extra_addresses.should eq(["10.0.0.9", "2001:db8::9"])
    params.count4.should eq(2)
    params.extras4.should eq(["10.0.0.9"])
    params.extras6.should eq(["2001:db8::9"])
  end

  it "takes a comma separated list from a form and defaults to none" do
    params = Hotdish::Web::Params.create(Hotdish::Web::Params::Fields{"name" => "web01", "extra_addresses" => "10.0.0.9, 10.0.0.10"})
    params.extra_ipv4.should eq(0)
    params.count4.should eq(2)
    Hotdish::Web::Params.create(Hotdish::Web::Params::Fields{"name" => "web01"}).extra_addresses.should be_empty
  end

  it "refuses a count that isn't a whole number" do
    expect_raises(Hotdish::VMs::ValidationError, /Extra IPv4 addresses must be a whole number/) do
      Hotdish::Web::Params.create(Hotdish::Web::Params::Fields{"name" => "web01", "extra_ipv4" => "two"})
    end
  end
end
