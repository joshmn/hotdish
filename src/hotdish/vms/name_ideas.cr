require "./names"
require "./vm"

module Hotdish
  module VMs
    module NameIdeas
      ADJECTIVES = %w(
        lukewarm soggy reheated leftover overcooked underseasoned microwaved freezerburnt gooey
        crusty lumpy chunky jiggly wobbly mushy greasy saucy cheesy buttery creamy crunchy
        crispy stale expired discounted clearance bootleg offbrand knockoff storebought homemade
        artisanal deluxe questionable suspicious sketchy dubious haunted cursed feral unhinged
        chaotic smug sassy judgy nosy petty clingy needy dramatic bashful sheepish flustered
        befuddled cranky grumpy sleepy sweaty damp moist sticky tacky overconfident
        underqualified undercaffeinated hungover unbothered unsupervised unlicensed overemployed
        semiretired aggressive apologetic reluctant lethargic wheezing squeaky creaky drafty
        frostbitten defrosted overstuffed tipsy decaf lowfat sugarfree extracrispy frumpy dapper
        gaudy flamboyant accidental emotional existential theatrical unpaid alleged honorary
        amateur municipal suburban rogue sneaky shifty itchy blurry rusty dusty musty glazed
        beige bland
      )

      NOUNS = %w(
        hotdish casserole tatertot jello meatloaf crockpot gravy ranch lefse lutefisk bratwurst
        cheesecurd pickle pierogi kolache walleye muskie bundt scotcheroo coleslaw fluff
        deviledegg cheeseball fondue meatball noodle dumpling crouton biscuit muffin waffle
        pretzel nugget rutabaga turnip parsnip zucchini tupperware cooler lawnchair minivan
        cardigan snowblower icehouse bingo raffle cornhole potluck fishfry spork ladle thermos
        coffeecan buffet hamster raccoon possum goose badger walrus moose loon gopher mosquito
        squirrel chipmunk ferret llama beaver muskrat pigeon seagull capybara wombat gremlin
        goblin wizard toaster fridge dishwasher uncle auntie grandma grandpa cousin neighbor
        usher treasurer bowler retiree substitute intern landlord lunchlady scarecrow lawnmower
        leafblower garagesale rummagesale doily quilt recliner ottoman jellymold punchbowl
      )

      ATTEMPTS = 25

      def self.suggest(random : Random = Random.new, &taken : String -> Bool) : String
        ATTEMPTS.times do
          name = pair(random)
          return name unless taken.call(name)
        end
        base = pair(random)
        (2..9999).each do |number|
          name = "#{base}-#{number}"
          return name unless taken.call(name)
        end
        "vm-#{random.hex(6)}"
      end

      def self.suggest(random : Random = Random.new) : String
        suggest(random) { |name| !Repo.find_by_name?(name).nil? }
      end

      def self.pair(random : Random) : String
        "#{ADJECTIVES.sample(random)}-#{NOUNS.sample(random)}"
      end
    end
  end
end
