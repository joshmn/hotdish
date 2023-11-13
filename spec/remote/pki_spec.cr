require "./remote_helper"

describe Hotdish::Remote::PKI do
  before_each do
    SpecSupport.remote_paths
    SpecSupport.real_shell
  end

  it "creates a CA and a server certificate that verify with the openssl CLI" do
    Hotdish::Remote::PKI.ensure_server(["panel.tailnet.ts.net"])
    ca = Hotdish::Remote::PKI.ca_path
    server = Hotdish::Remote::PKI.server_cert_path
    File.exists?(ca).should be_true
    (File.info(Hotdish::Remote::PKI.ca_key_path).permissions.value & 0o077).should eq(0)
    Hotdish::Remote::PKI.verify(server, ca, "sslserver").should be_true
    Hotdish::Shell.run("openssl", ["x509", "-in", server, "-noout", "-checkhost", "panel.tailnet.ts.net"]).stdout.should_not contain("NOT match")
    Hotdish::Shell.run("openssl", ["x509", "-in", server, "-noout", "-checkip", "127.0.0.1"]).stdout.should_not contain("NOT match")
    Hotdish::Shell.run("openssl", ["x509", "-in", server, "-noout", "-checkhost", "other.example"]).stdout.should contain("does NOT match")
  end

  it "keeps the same CA on the second call" do
    Hotdish::Remote::PKI.ensure_ca
    first = Hotdish::Remote::PKI.ca_fingerprint
    Hotdish::Remote::PKI.ensure_ca
    Hotdish::Remote::PKI.ca_fingerprint.should eq(first)
    first.size.should eq(64)
  end

  it "signs an agent CSR and the chain verifies for client auth" do
    Hotdish::Remote::PKI.ensure_ca
    key = File.join(Hotdish::Paths.agent_keys, "agent.key")
    csr = Hotdish::Remote::PKI.generate_csr(key, "hotdish-agent")
    csr.should contain("CERTIFICATE REQUEST")
    pem = Hotdish::Remote::PKI.sign_agent_csr(csr)
    path = File.join(SpecSupport.tmpdir, "agent.pem")
    File.write(path, pem)
    Hotdish::Remote::PKI.verify(path, Hotdish::Remote::PKI.ca_path, "sslclient").should be_true
    Hotdish::Remote::PKI.verify(path, Hotdish::Remote::PKI.ca_path, "sslserver").should be_false
    Hotdish::Remote::PKI.fingerprint(pem).size.should eq(64)
    Hotdish::Remote::PKI.fingerprint(pem).should_not eq(Hotdish::Remote::PKI.ca_fingerprint)
  end

  it "does not verify a certificate from another CA" do
    Hotdish::Remote::PKI.ensure_ca
    other = SpecSupport.tmpdir
    original = Hotdish::Paths.root
    key = File.join(other, "k.key")
    csr = Hotdish::Remote::PKI.generate_csr(key, "x")
    pem = Hotdish::Remote::PKI.sign_agent_csr(csr)
    path = File.join(other, "agent.pem")
    File.write(path, pem)
    Hotdish::Paths.root = SpecSupport.tmpdir
    Hotdish::Remote::PKI.ensure_ca
    Hotdish::Remote::PKI.verify(path, Hotdish::Remote::PKI.ca_path).should be_false
    Hotdish::Paths.root = original
  end

  it "rejects a garbage CSR" do
    Hotdish::Remote::PKI.ensure_ca
    expect_raises(Hotdish::Remote::PKIError) { Hotdish::Remote::PKI.sign_agent_csr("nonsense") }
  end
end
