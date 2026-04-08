require "../spec_helper"
require "../../src/hotdish/auth/**"

RFC_SECRET = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

describe Hotdish::Auth::Base32 do
  it "round trips arbitrary bytes" do
    [1, 5, 10, 20, 33].each do |size|
      data = Random::Secure.random_bytes(size)
      Hotdish::Auth::Base32.decode(Hotdish::Auth::Base32.encode(data)).should eq(data)
    end
  end

  it "matches the RFC 4648 vectors" do
    Hotdish::Auth::Base32.encode("foobar".to_slice).should eq("MZXW6YTBOI")
    Hotdish::Auth::Base32.encode("foob".to_slice).should eq("MZXW6YQ")
    String.new(Hotdish::Auth::Base32.decode("mzxw 6ytb-oi==")).should eq("foobar")
  end

  it "rejects characters outside the alphabet" do
    expect_raises(Hotdish::Auth::Error) { Hotdish::Auth::Base32.decode("AB1!") }
  end
end

describe Hotdish::Auth::TOTP do
  it "implements HMAC-SHA1 the same way OpenSSL does" do
    [5, 20, 64, 65, 131].each do |key_size|
      key = Random::Secure.random_bytes(key_size)
      message = Random::Secure.random_bytes(8)
      Hotdish::Auth::TOTP.hmac_sha1(key, message).should eq(OpenSSL::HMAC.digest(:sha1, key, message))
    end
  end

  it "matches the RFC 6238 SHA1 vectors truncated to six digits" do
    {
               59_i64 => "287082",
       1111111109_i64 => "081804",
       1111111111_i64 => "050471",
       1234567890_i64 => "005924",
       2000000000_i64 => "279037",
      20000000000_i64 => "353130",
    }.each do |seconds, expected|
      Hotdish::Auth::TOTP.code_at(RFC_SECRET, Time.unix(seconds)).should eq(expected)
    end
  end

  it "matches the RFC 4226 HOTP vectors" do
    key = "12345678901234567890".to_slice
    ["755224", "287082", "359152", "969429", "338314", "254676"].each_with_index do |expected, counter|
      Hotdish::Auth::TOTP.hotp(key, counter.to_i64).should eq(expected)
    end
  end

  it "accepts the previous, current and next step and nothing wider" do
    now = Time.unix(1111111109)
    [-2, -1, 0, 1, 2].each do |offset|
      code = Hotdish::Auth::TOTP.code_at(RFC_SECRET, now + (offset * 30).seconds)
      result = Hotdish::Auth::TOTP.verify(RFC_SECRET, code, now)
      if offset.abs <= 1
        result.should eq(Hotdish::Auth::TOTP.step_for(now) + offset)
      else
        result.should be_nil
      end
    end
  end

  it "refuses a step that was already used" do
    now = Time.unix(1111111109)
    code = Hotdish::Auth::TOTP.code_at(RFC_SECRET, now)
    step = Hotdish::Auth::TOTP.verify(RFC_SECRET, code, now).as(Int64)
    Hotdish::Auth::TOTP.verify(RFC_SECRET, code, now, after_step: step).should be_nil
    Hotdish::Auth::TOTP.verify(RFC_SECRET, code, now, after_step: step - 1).should eq(step)
  end

  it "rejects malformed codes" do
    now = Time.unix(59)
    ["", "28708", "2870822", "abcdef", "28 7082x"].each do |code|
      Hotdish::Auth::TOTP.verify(RFC_SECRET, code, now).should be_nil
    end
    Hotdish::Auth::TOTP.verify(RFC_SECRET, "287 082", now).should_not be_nil
  end

  it "builds an otpauth uri" do
    uri = Hotdish::Auth::TOTP.otpauth_uri("ABCDEFGH", "ad min@example.com")
    uri.should start_with("otpauth://totp/Hot%20Dish")
    uri.should contain("secret=ABCDEFGH")
    uri.should contain("issuer=Hot%20Dish")
    uri.should_not contain(" ")
  end

  it "generates 160 bit secrets" do
    secret = Hotdish::Auth::TOTP.generate_secret
    secret.size.should eq(32)
    Hotdish::Auth::Base32.decode(secret).size.should eq(20)
    Hotdish::Auth::TOTP.generate_secret.should_not eq(secret)
  end
end
