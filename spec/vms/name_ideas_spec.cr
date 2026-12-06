require "./support/all"

describe Hotdish::VMs::NameIdeas do
  it "only uses words that make a valid vm name and never repeats one" do
    words = Hotdish::VMs::NameIdeas::ADJECTIVES + Hotdish::VMs::NameIdeas::NOUNS
    words.each { |word| word.should match(/\A[a-z]+\z/) }
    Hotdish::VMs::NameIdeas::ADJECTIVES.uniq.size.should eq(Hotdish::VMs::NameIdeas::ADJECTIVES.size)
    Hotdish::VMs::NameIdeas::NOUNS.uniq.size.should eq(Hotdish::VMs::NameIdeas::NOUNS.size)
    longest = Hotdish::VMs::NameIdeas::ADJECTIVES.max_of(&.size) + Hotdish::VMs::NameIdeas::NOUNS.max_of(&.size) + "-9999".size + 1
    longest.should be <= Hotdish::VMs::Names::LIMIT
  end

  it "suggests an adjective and a noun" do
    name = Hotdish::VMs::NameIdeas.suggest(Random.new(42)) { false }
    adjective, noun = name.split("-")
    Hotdish::VMs::NameIdeas::ADJECTIVES.should contain(adjective)
    Hotdish::VMs::NameIdeas::NOUNS.should contain(noun)
    Hotdish::VMs::Names.valid?(name).should be_true
  end

  it "adds a number once the plain pairs keep coming up taken" do
    name = Hotdish::VMs::NameIdeas.suggest(Random.new(7)) { |candidate| !candidate.matches?(/-\d+\z/) }
    name.should match(/\A[a-z]+-[a-z]+-\d+\z/)
    Hotdish::VMs::Names.valid?(name).should be_true
  end

  it "skips a name an existing vm already has" do
    VMSpec.setup
    VMSpec.seed_pool
    first = Hotdish::VMs::NameIdeas.suggest(Random.new(1))
    Hotdish::VMs::Service.create(VMSpec.params(first), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::NameIdeas.suggest(Random.new(1)).should_not eq(first)
  end
end
