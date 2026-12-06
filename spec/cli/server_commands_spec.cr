require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

Hotdish::Auth.bcrypt_cost = 4
Hotdish::Auth::RecoveryCodes.cost = 4

describe "hotdish admin reset-2fa" do
  it "turns two factor off, drops recovery codes and sessions, and records it" do
    id = Hotdish::Auth.create_user("josh", "correct horse battery")
    _, session_id = Hotdish::Auth::Sessions.create(id)
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, session_id)
    Hotdish::Auth::TwoFactor.confirm_setup(id, session_id, Hotdish::Auth::TOTP.code_at(secret), Time.utc).should be_true
    Hotdish::Auth::RecoveryCodes.generate(id)

    code, output = CLISupport.capture { Hotdish::CLI::ServerCommands.reset_two_factor("JOSH", Hotdish::Audit::Actor.new("cli")) }

    code.should eq(0)
    output.should contain("reset two factor for josh")
    Hotdish::Auth::TwoFactor.enabled?(id).should be_false
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(0)
    Hotdish::Auth::Sessions.count_for(id).should eq(0)
    Hotdish.db.reader.query_one("SELECT actor || ' ' || target FROM audit_log WHERE action = 'user.totp_reset'", as: String).should eq("cli josh")
  end

  it "fails for a user that doesn't exist" do
    expect_raises(Hotdish::CLI::Failure, /no user named nobody/) do
      Hotdish::CLI::ServerCommands.reset_two_factor("nobody", Hotdish::Audit::Actor.new("cli"))
    end
  end
end
