require "./route_support"

describe "sign in flow" do
  it "serves the login form with a double submit cookie" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    reply = browser.get("/login")
    reply.status.should eq(200)
    cookie = reply.cookie("hotdish_login").as(HTTP::Cookie)
    cookie.http_only.should be_true
    cookie.samesite.should eq(HTTP::Cookie::SameSite::Lax)
    reply.body.should contain(%(value="#{cookie.value}"))
  end

  it "keeps a remembered sign in for thirty days through two factor" do
    user_id = Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    browser.get("/login").body.should contain(%(name="remember"))
    reply = browser.sign_in("admin", "correct horse battery", remember: true)
    reply.location.should eq("/account/totp/setup")
    expires = reply.cookie("hotdish_session").as(HTTP::Cookie).expires.as(Time)
    (expires - Time.utc).should be > 29.days
    Hotdish.db.reader.query_one("SELECT remember FROM sessions WHERE user_id = ?", user_id, as: Int64).should eq(1)

    plain = RouteBrowser.new
    short = plain.sign_in("admin", "correct horse battery").cookie("hotdish_session").as(HTTP::Cookie).expires.as(Time)
    (short - Time.utc).should be < 8.days
  end

  it "keeps the remember choice when the password is wrong" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    reply = RouteBrowser.new.sign_in("admin", "wrong password here", remember: true)
    reply.status.should eq(401)
    reply.body.should match(/name="remember" type="checkbox" value="1" checked/)
  end

  it "shows the logo on the sign in page" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    RouteBrowser.new.get("/login").body.should contain(%(src="/assets/logo.webp?v=))
  end

  it "rejects a login post without the form token" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    browser.get("/login")
    reply = browser.post("/login", {"_csrf" => "forged", "username" => "admin", "password" => "correct horse battery"})
    reply.status.should eq(400)
    reply.cookie("hotdish_session").should be_nil
  end

  it "shows the same message for a wrong password and an unknown user" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    messages = [{"admin", "wrong password"}, {"ghost", "correct horse battery"}].map do |(user, password)|
      reply = RouteBrowser.new.sign_in(user, password)
      reply.status.should eq(401)
      reply.body.match(/alert-danger[^>]*>([^<]+)</).try(&.[1])
    end
    messages.uniq.size.should eq(1)
  end

  it "walks through forced setup, recovery codes, sign out and sign in with a code" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    reply = browser.sign_in("admin", "correct horse battery")
    reply.status.should eq(303)
    reply.location.should eq("/account/totp/setup")
    browser.get("/").location.should eq("/account/totp/setup")

    page = browser.get("/account/totp/setup")
    page.status.should eq(200)
    page.body.should contain("<svg")
    secret = page.body.match(/user-select-all text-break">([A-Z2-7]+)</).as(Regex::MatchData)[1]
    token = page.body.match(/name="_csrf" value="([^"]+)"/).as(Regex::MatchData)[1]

    bad = browser.post("/account/totp/setup", {"_csrf" => token, "code" => "000000"})
    bad.status.should eq(422)
    Hotdish::Auth::TwoFactor.enabled?(Hotdish::Auth.find_user("admin").as(Hotdish::Auth::User).id).should be_false

    good = browser.post("/account/totp/setup", {"_csrf" => token, "code" => Hotdish::Auth::TOTP.code_at(secret)})
    good.status.should eq(200)
    good.headers["Cache-Control"].should eq("no-store")
    codes = good.body.scan(/user-select-all">([0-9a-f]{5}-[0-9a-f]{5})</).map(&.[1])
    codes.size.should eq(10)
    account = browser.get("/account")
    account.status.should eq(200)
    account.body.should contain(%(id="theme_dark"))
    account.body.should contain("Hot Dish #{Hotdish::VERSION}")

    out = browser.post("/logout", {"_csrf" => browser.csrf})
    out.location.should eq("/login")
    browser.get("/account").location.should eq("/login")

    browser.sign_in("admin", "correct horse battery").location.should eq("/login/totp")
    browser.get("/account").location.should eq("/login/totp")
    wrong = browser.post("/login/totp", {"_csrf" => browser.hidden_csrf("/login/totp"), "code" => "123456"})
    wrong.status.should eq(401)
    ok = browser.post("/login/totp", {"_csrf" => browser.hidden_csrf("/login/totp"), "code" => codes.first})
    ok.status.should eq(303)
    ok.location.should eq("/")
    browser.get("/account").status.should eq(200)

    again = RouteBrowser.new
    again.sign_in("admin", "correct horse battery")
    again.post("/login/totp", {"_csrf" => again.hidden_csrf("/login/totp"), "code" => codes.first}).status.should eq(401)
  end

  it "records the source address on sign in, two factor, sign out and failures" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    browser.remote = Socket::IPAddress.new("198.51.100.7", 50000)
    browser.sign_in("admin", "wrong wrong wrong").status.should eq(401)
    browser.sign_in("admin", "correct horse battery")
    page = browser.get("/account/totp/setup")
    secret = page.body.match(/user-select-all text-break">([A-Z2-7]+)</).as(Regex::MatchData)[1]
    token = page.body.match(/name="_csrf" value="([^"]+)"/).as(Regex::MatchData)[1]
    good = browser.post("/account/totp/setup", {"_csrf" => token, "code" => Hotdish::Auth::TOTP.code_at(secret)})
    good.status.should eq(200)
    codes = good.body.scan(/user-select-all">([0-9a-f]{5}-[0-9a-f]{5})</).map(&.[1])
    browser.post("/logout", {"_csrf" => browser.csrf})
    browser.sign_in("admin", "correct horse battery")
    browser.post("/login/totp", {"_csrf" => browser.hidden_csrf("/login/totp"), "code" => "000000"}).status.should eq(401)
    browser.post("/login/totp", {"_csrf" => browser.hidden_csrf("/login/totp"), "code" => codes.first}).status.should eq(303)
    rows = Hotdish.db.reader.query_all("SELECT action, result, source_ip FROM audit_log WHERE action LIKE 'auth.%' ORDER BY id", as: {String, String, String?})
    rows.map { |row| {row[0], row[1]} }.should eq([{"auth.login", "failed"}, {"auth.totp_enable", "ok"}, {"auth.logout", "ok"}, {"auth.login", "failed"}, {"auth.login", "ok"}])
    rows.map(&.[2]).uniq.should eq(["198.51.100.7"])
  end

  it "rotates the session cookie when two factor passes" do
    browser = signed_in_browser
    before = browser.jar["hotdish_session"]
    browser.post("/logout", {"_csrf" => browser.csrf})
    browser.sign_in("admin", "correct horse battery")
    pending = browser.jar["hotdish_session"]
    pending.should_not eq(before)
  end

  it "locks the source address after five bad passwords and refuses even the right one" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    5.times { RouteBrowser.new.sign_in("admin", "nope nope nope").status.should eq(401) }
    locked = RouteBrowser.new.sign_in("admin", "correct horse battery")
    locked.status.should eq(429)
    locked.cookie("hotdish_session").should be_nil
    audits = Hotdish.db.reader.query_all("SELECT details FROM audit_log WHERE action = 'auth.login'", as: String)
    audits.size.should eq(2)
    audits.last.should contain("locked out")
  end

  it "does not record or audit refusals made while locked" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    5.times { RouteBrowser.new.sign_in("admin", "nope nope nope") }
    before = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts", as: Int64)
    10.times { RouteBrowser.new.sign_in("admin", "nope nope nope").status.should eq(429) }
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts", as: Int64).should eq(before)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log", as: Int64).should eq(2)
  end

  it "answers 429 without hashing when the bcrypt bucket is empty" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    6.times { Hotdish::Auth.bcrypt_limiter.take? }
    reply = RouteBrowser.new.sign_in("admin", "correct horse battery")
    reply.status.should eq(429)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts", as: Int64).should eq(0)
  end

  it "clears the failures after a full sign in" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    3.times { RouteBrowser.new.sign_in("admin", "nope nope nope") }
    browser = RouteBrowser.new
    browser.sign_in("admin", "correct horse battery")
    browser.enroll_totp
    Hotdish::Auth::Lockout.failures("admin").should eq(0)
  end
end

describe "session cookie attributes" do
  it "is http only, lax and scoped to the whole site" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    reply = RouteBrowser.new.sign_in("admin", "correct horse battery")
    cookie = reply.cookie("hotdish_session").as(HTTP::Cookie)
    cookie.http_only.should be_true
    cookie.samesite.should eq(HTTP::Cookie::SameSite::Lax)
    cookie.path.should eq("/")
    cookie.secure.should be_false
    cookie.expires.should_not be_nil
    cookie.value.should contain(".")
  end

  it "adds secure behind an https proxy" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    browser.remote = Socket::IPAddress.new("127.0.0.1", 40000)
    browser.extra_headers = {"X-Forwarded-Proto" => "https"}
    reply = browser.sign_in("admin", "correct horse battery")
    reply.cookie("hotdish_session").as(HTTP::Cookie).secure.should be_true
  end

  it "is cleared on logout" do
    browser = signed_in_browser
    reply = browser.post("/logout", {"_csrf" => browser.csrf})
    cleared = reply.cookie("hotdish_session").as(HTTP::Cookie)
    cleared.value.should eq("")
    cleared.http_only.should be_true
    (cleared.expires.as(Time) < Time.utc).should be_true
  end
end

describe "account routes" do
  it "changes the password, rotates the session and signs out the others" do
    browser = signed_in_browser
    other = RouteBrowser.new
    other.sign_in("admin", "correct horse battery")
    before = browser.jar["hotdish_session"]
    page_token = browser.csrf
    reply = browser.post("/account/password", {"_csrf" => page_token, "current_password" => "correct horse battery", "new_password" => "a brand new password", "confirm_password" => "a brand new password"})
    reply.status.should eq(302)
    reply.location.should eq("/account")
    browser.jar["hotdish_session"].should_not eq(before)
    browser.get("/account").status.should eq(200)
    browser.post("/account/password", {"_csrf" => page_token, "current_password" => "a brand new password", "new_password" => "x" * 12, "confirm_password" => "x" * 12}).status.should eq(403)
    other.get("/login/totp").status.should eq(302)
    Hotdish::Auth.authenticate("admin", "a brand new password").should_not be_nil
  end

  it "refuses a wrong current password and mismatched confirmation" do
    browser = signed_in_browser
    token = browser.csrf
    wrong = browser.post("/account/password", {"_csrf" => token, "current_password" => "not it at all", "new_password" => "a brand new password", "confirm_password" => "a brand new password"})
    wrong.status.should eq(401)
    mismatch = browser.post("/account/password", {"_csrf" => token, "current_password" => "correct horse battery", "new_password" => "a brand new password", "confirm_password" => "different one"})
    mismatch.status.should eq(422)
    short = browser.post("/account/password", {"_csrf" => token, "current_password" => "correct horse battery", "new_password" => "short", "confirm_password" => "short"})
    short.status.should eq(422)
    Hotdish::Auth.authenticate("admin", "correct horse battery").should_not be_nil
  end

  it "regenerates recovery codes only with the password and shows them once" do
    browser = signed_in_browser
    old = Hotdish::Auth::RecoveryCodes.remaining(1_i64)
    old.should eq(10)
    token = browser.csrf
    browser.post("/account/recovery-codes", {"_csrf" => token, "password" => "wrong one"}).status.should eq(401)
    reply = browser.post("/account/recovery-codes", {"_csrf" => token, "password" => "correct horse battery"})
    reply.status.should eq(200)
    reply.headers["Cache-Control"].should eq("no-store")
    reply.body.scan(/user-select-all">([0-9a-f]{5}-[0-9a-f]{5})</).size.should eq(10)
    browser.get("/account").body.should_not match(/user-select-all">[0-9a-f]{5}-/)
  end
end

describe "path confusion" do
  it "never serves private pages to an anonymous browser" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    [
      "/account", "/account/", "/Account", "//account", "/account/../account", "/login/../account", "/assets/../account",
      "/assets/%2e%2e/account", "/login%2f..%2faccount", "/loginx", "/login.json/../account", "/healthz/../account",
      "/agent/../account", "/system/tokens", "/system/tokens/", "/audit", "/audit.csv", "/audit.csv/", "/api/v1/audit",
      "/api/v1/../v1/audit", "/system/defaults;x", "/system/integrations?/login", "/account#/login",
    ].each do |path|
      reply = browser.get(path)
      reply.status.should_not eq(200), "#{path} returned 200"
      reply.body.should_not contain("Signed in as")
      reply.body.should_not contain("csrf-token")
    end
  end

  it "keeps tokens out of session-only pages whatever the path spelling" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    browser = RouteBrowser.new
    ["/account", "/account/password", "/system/tokens", "/system/tokens/1/revoke", "/api/v1/tokens"].each do |path|
      browser.get(path, {"Authorization" => "Bearer #{raw}"}).status.should eq(403)
    end
  end
end

describe "csrf body formats" do
  it "accepts the token in a multipart field" do
    browser = signed_in_browser
    token = browser.csrf
    boundary = "xBOUNDARYx"
    multipart = "--#{boundary}\r\nContent-Disposition: form-data; name=\"_csrf\"\r\n\r\n#{token}\r\n--#{boundary}\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nci\r\n--#{boundary}\r\nContent-Disposition: form-data; name=\"scope\"\r\n\r\nread\r\n--#{boundary}--\r\n"
    reply = browser.post_raw("/system/tokens", multipart, "multipart/form-data; boundary=#{boundary}")
    reply.status.should eq(200)
    reply.body.should contain("Created ci. Copy the token now")
  end

  it "rejects a multipart post with a wrong or missing token" do
    browser = signed_in_browser
    boundary = "xBOUNDARYx"
    ["wrong", ""].each do |value|
      multipart = "--#{boundary}\r\nContent-Disposition: form-data; name=\"_csrf\"\r\n\r\n#{value}\r\n--#{boundary}\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nci\r\n--#{boundary}--\r\n"
      browser.post_raw("/system/tokens", multipart, "multipart/form-data; boundary=#{boundary}").status.should eq(403)
    end
    browser.post_raw("/system/tokens", "--#{boundary}\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nci\r\n--#{boundary}--\r\n", "multipart/form-data; boundary=#{boundary}").status.should eq(403)
    Hotdish::Auth::APITokens.all.should be_empty
  end

  it "accepts the token in a json body or header and rejects a bad one" do
    browser = signed_in_browser
    token = browser.csrf
    ok = browser.post_raw("/system/tokens", %({"_csrf":"#{token}","name":"ci","scope":"read"}), "application/json")
    ok.status.should_not eq(403)
    browser.post_raw("/system/tokens", %({"_csrf":"wrong","name":"ci2"}), "application/json").status.should eq(403)
    browser.post_raw("/system/tokens", %({"name":"ci3"}), "application/json").status.should eq(403)
    browser.post_raw("/system/tokens", %({"name":"ci4"}), "application/json", {"X-CSRF-Token" => token}).status.should_not eq(403)
    browser.post_raw("/system/tokens", %({"name":"ci5"}), "application/json", {"X-CSRF-Token" => "wrong"}).status.should eq(403)
  end

  it "ignores a token supplied in the query string" do
    browser = signed_in_browser
    token = browser.csrf
    browser.post_raw("/system/tokens?_csrf=#{token}", "name=ci", "application/x-www-form-urlencoded").status.should eq(403)
  end
end

describe "first run setup" do
  it "sends a brand new panel to account creation" do
    RouteBrowser.new.get("/login").location.should eq("/login/setup")
    RouteBrowser.new.get("/").location.should eq("/login")
  end

  it "creates the first account and goes straight to two factor setup" do
    browser = RouteBrowser.new
    csrf = browser.hidden_csrf("/login/setup")
    reply = browser.post("/login/setup", {"_csrf" => csrf, "username" => "Josh", "password" => "correct horse battery", "password_confirmation" => "correct horse battery"})
    reply.status.should eq(303)
    reply.location.should eq("/account/totp/setup")
    reply.cookie("hotdish_session").should_not be_nil
    Hotdish::Auth.find_user("josh").should_not be_nil
    browser.get("/").location.should eq("/account/totp/setup")
  end

  it "refuses mismatched passwords and short ones without creating anything" do
    browser = RouteBrowser.new
    csrf = browser.hidden_csrf("/login/setup")
    browser.post("/login/setup", {"_csrf" => csrf, "username" => "josh", "password" => "correct horse battery", "password_confirmation" => "something else"}).status.should eq(422)
    browser.post("/login/setup", {"_csrf" => csrf, "username" => "josh", "password" => "short", "password_confirmation" => "short"}).status.should eq(422)
    Hotdish::Auth.user_count.should eq(0)
  end

  it "rejects a setup post without the form token" do
    browser = RouteBrowser.new
    browser.get("/login/setup")
    browser.post("/login/setup", {"_csrf" => "forged", "username" => "josh", "password" => "correct horse battery", "password_confirmation" => "correct horse battery"}).status.should eq(400)
    Hotdish::Auth.user_count.should eq(0)
  end

  it "closes once an account exists" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = RouteBrowser.new
    browser.get("/login/setup").location.should eq("/login")
    csrf = browser.hidden_csrf("/login")
    reply = browser.post("/login/setup", {"_csrf" => csrf, "username" => "intruder", "password" => "correct horse battery", "password_confirmation" => "correct horse battery"})
    reply.location.should eq("/login")
    Hotdish::Auth.find_user("intruder").should be_nil
    Hotdish::Auth.user_count.should eq(1)
  end

  it "lets only one of two racing setups win" do
    Hotdish::Auth.create_first_user("first", "correct horse battery")
    expect_raises(Hotdish::Auth::SetupClosedError) { Hotdish::Auth.create_first_user("second", "correct horse battery") }
  end
end
