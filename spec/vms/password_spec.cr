require "../spec_helper"
require "../../src/hotdish/vms/password"

describe Hotdish::VMs::Password do
  describe ".crypt" do
    it "matches the test vectors from the SHA-crypt reference" do
      vectors = [
        {"$6$saltstring", "Hello world!",
         "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"},
        {"$6$rounds=10000$saltstringsaltstring", "Hello world!",
         "$6$rounds=10000$saltstringsaltst$OW1/O6BYHV6BcXZu8QVeXbDWra3Oeqh0sbHbbMCVNSnCM/UrjmM0Dp8vOuZeHBy/YTBmSK6H9qs/y3RnOaw5v."},
        {"$6$rounds=5000$toolongsaltstring", "This is just a test",
         "$6$rounds=5000$toolongsaltstrin$lQ8jolhgVRVhY4b5pZKaysCLi0QBxGoNeKQzQ3glMhwllF7oGDZxUhx1yxdYcz/e1JSbq3y6JMxxl8audkUEm0"},
        {"$6$rounds=1400$anotherlongsaltstring", "a very much longer text to encrypt.  This one even stretches over morethan one line.",
         "$6$rounds=1400$anotherlongsalts$POfYwTEok97VWcjxIiSOjiykti.o/pQs.wPvMxQ6Fm7I6IoYN3CmLs66x9t0oSwbtEW7o7UmJEiDwGqd8p4ur1"},
        {"$6$rounds=77777$short", "we have a short salt string but not a short password",
         "$6$rounds=77777$short$WuQyW2YR.hBNpjjRhpYD/ifIw05xdfeEyQoMxIXbkvr0gge1a1x3yRULJ5CCaUeOxFmtlcGZelFl5CxtgfiAc0"},
        {"$6$rounds=123456$asaltof16chars..", "a short string",
         "$6$rounds=123456$asaltof16chars..$BtCwjqMJGx5hrJhZywWvt0RLE8uZ4oPwcelCjmw2kSYu.Ec6ycULevoBK25fs2xXgMNrCzIMVcgEJAstJeonj1"},
        {"$6$rounds=10$roundstoolow", "the minimum number is still observed",
         "$6$rounds=1000$roundstoolow$kUMsbe306n21p9R.FRkW3IGn.S9NPN0x50YhH1xhLsPuWGsUSklZt58jaTfF4ZEQpyUNGc0dqbpBYYBaHHrsX."},
      ]
      vectors.each do |(setting, password, expected)|
        Hotdish::VMs::Password.crypt(password, setting).should eq(expected)
      end
    end

    it "handles passwords longer than one digest and multibyte text" do
      long = "x" * 200
      Hotdish::VMs::Password.crypt(long, "$6$saltstring").should eq("$6$saltstring$t389DMhSoo4E0ZoBwi6pljSVVV2g3aqHWf0TDNhYgN8bq.ZZvSs36oL5OhBAJhEa0qstQyuXVFSHD/d.cFQMw0")
      Hotdish::VMs::Password.crypt(String.new(Bytes[0x70, 0xc3, 0xa4, 0x73, 0x73, 0x77, 0xc3, 0xb6, 0x72, 0x64, 0x2d, 0x6b, 0xc3, 0xa4, 0x73, 0x65]), "$6$saltstring").should eq("$6$saltstring$Kq5uyQuKU5UZ9eqy7j5HpmrSP5AqFDoIdMOYjApUDKGLHW.hrrPmzSSpZAKoYIwtQqtMMVAPbB91VbTEzjU19.")
    end

    it "refuses settings for other algorithms" do
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Password.crypt("secret", "$1$abc") }
    end
  end

  describe ".hash" do
    it "makes a $6$ hash with a fresh salt and the configured rounds" do
      Hotdish::VMs::Password.rounds = 5000
      first = Hotdish::VMs::Password.hash("correct horse")
      second = Hotdish::VMs::Password.hash("correct horse")
      first.should start_with("$6$rounds=5000$")
      first.should_not eq(second)
      Hotdish::VMs::Password.hash_like?(first).should be_true
      Hotdish::VMs::Password.crypt("correct horse", first).should eq(first)
    ensure
      Hotdish::VMs::Password.rounds = Hotdish::VMs::Password::ROUNDS
    end

    it "refuses short, long and control-character passwords" do
      expect_raises(Hotdish::VMs::ValidationError, /at least 8/) { Hotdish::VMs::Password.hash("short") }
      expect_raises(Hotdish::VMs::ValidationError, /longer than 128/) { Hotdish::VMs::Password.hash("a" * 129) }
      expect_raises(Hotdish::VMs::ValidationError, /line break/) { Hotdish::VMs::Password.hash("abcdefgh\nijk") }
      expect_raises(Hotdish::VMs::ValidationError, /type a password/) { Hotdish::VMs::Password.hash("") }
    end
  end

  describe ".generate" do
    it "makes four groups of five easy to type characters" do
      password = Hotdish::VMs::Password.generate
      password.should match(/\A[a-km-np-z2-9]{5}(-[a-km-np-z2-9]{5}){3}\z/)
      Hotdish::VMs::Password.generate.should_not eq(password)
    end
  end

  describe ".check_hash!" do
    it "accepts sha-512, sha-256 and yescrypt hashes" do
      sha512 = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"
      Hotdish::VMs::Password.check_hash!(" #{sha512}\n").should eq(sha512)
      Hotdish::VMs::Password.check_hash!("$5$saltstring$5B8vYYiY.CVt1RlTTf8KbXBH3hsxY/GNooZaBBGWEc5").should start_with("$5$")
      Hotdish::VMs::Password.check_hash!("$y$j9T$PaFvC6gcWx4Mb8GQn5Ufd.$y5mOqsK1TEnuuCZ6Fa6DgLjmlQyNSNZCmpXLLcPn7m.").should start_with("$y$")
    end

    it "refuses plain text, other schemes and anything with a line break" do
      ["hunter22hunter22", "$1$abc$def", "$6$salt$short", "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1\nroot::0:0"].each do |text|
        expect_raises(Hotdish::VMs::ValidationError, /crypt hash/) { Hotdish::VMs::Password.check_hash!(text) }
      end
    end
  end
end
