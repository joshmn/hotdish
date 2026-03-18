require "./route_support"

def public_browser(address : String = "203.0.113.7", https : Bool = true) : RouteBrowser
  browser = RouteBrowser.new
  if https
    browser.remote = Socket::IPAddress.new("127.0.0.1", 40000)
    browser.extra_headers = {"X-Forwarded-Proto" => "https", "X-Forwarded-For" => address}
  else
    browser.remote = Socket::IPAddress.new(address, 40000)
  end
  browser
end

describe "a panel marked as reachable from the internet" do
  before_each do
    Hotdish::Settings.set("panel.public", "true")
    Hotdish::Auth.create_user("admin", "correct horse battery")
  end

  it "refuses to sign in over plain http from another machine and says why" do
    browser = public_browser(https: false)
    page = browser.get("/login")
    page.body.should contain("only signs you in over HTTPS")
    reply = browser.sign_in("admin", "correct horse battery")
    reply.status.should eq(403)
    reply.cookie("hotdish_session").should be_nil
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts", as: Int64).should eq(0)
  end

  it "still lets an ssh tunnel on the machine itself sign in" do
    browser = public_browser("127.0.0.1", https: false)
    reply = browser.sign_in("admin", "correct horse battery")
    reply.status.should eq(303)
    reply.cookie("hotdish_session").as(HTTP::Cookie).secure.should be_false
  end

  it "ignores a forwarded https header sent straight from another machine" do
    browser = public_browser(https: false)
    browser.extra_headers = {"X-Forwarded-Proto" => "https"}
    reply = browser.sign_in("admin", "correct horse battery")
    reply.status.should eq(403)
    reply.cookie("hotdish_session").should be_nil
  end

  it "trusts a proxy listed in panel.trusted_proxies, like a docker gateway" do
    Hotdish::Settings.set("panel.trusted_proxies", "172.16.0.0/12")
    browser = public_browser(https: false)
    browser.remote = Socket::IPAddress.new("172.17.0.1", 40000)
    browser.extra_headers = {"X-Forwarded-Proto" => "https", "X-Forwarded-For" => "198.51.100.9"}
    reply = browser.sign_in("admin", "correct horse battery")
    reply.status.should eq(303)
    reply.cookie("hotdish_session").as(HTTP::Cookie).secure.should be_true
  end

  it "marks every session cookie secure behind the https proxy" do
    browser = public_browser
    browser.remote = Socket::IPAddress.new("127.0.0.1", 40000)
    browser.extra_headers = {"X-Forwarded-Proto" => "https", "X-Forwarded-For" => "198.51.100.4"}
    reply = browser.sign_in("admin", "correct horse battery")
    reply.cookie("hotdish_session").as(HTTP::Cookie).secure.should be_true
  end

  it "keeps a fresh account out until two factor is set up" do
    browser = public_browser
    reply = browser.sign_in("admin", "correct horse battery")
    reply.location.should eq("/account/totp/setup")
    browser.get("/system/defaults").location.should eq("/account/totp/setup")
    browser.enroll_totp
    browser.get("/system/defaults").status.should eq(200)
  end

  it "blocks an address that keeps failing across many usernames" do
    20.times { |index| Hotdish::Auth.bcrypt_limiter.reset; public_browser.sign_in("someone#{index}", "nope nope nope").status.should eq(401) }
    Hotdish::Auth.bcrypt_limiter.reset
    locked = public_browser.sign_in("admin", "correct horse battery")
    locked.status.should eq(429)
    other = public_browser("198.51.100.9").sign_in("admin", "correct horse battery")
    other.status.should eq(303)
  end
end

describe "a private panel" do
  it "keeps the old rules: no per address block across usernames and plain http works" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    20.times { |index| Hotdish::Auth.bcrypt_limiter.reset; public_browser(https: false).sign_in("someone#{index}", "nope nope nope") }
    Hotdish::Auth.bcrypt_limiter.reset
    reply = public_browser(https: false).sign_in("admin", "correct horse battery")
    reply.status.should eq(303)
    reply.cookie("hotdish_session").as(HTTP::Cookie).secure.should be_false
  end
end
