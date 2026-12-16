require 'spec_helper'

# Where a test sets a ruleset selector, places select their ruleset by `region`.
describe 'Rulesets' do
  include ActiveSupport::Testing::TimeHelpers

  around do |example|
    example.run
  ensure
    LaForge.ruleset_selector = nil
  end

  let!(:business_registry) { LaForge::DataSource.create!(key: 'business_registry', precedence: 41) }
  let!(:cadastre) { LaForge::DataSource.create!(key: 'cadastre', precedence: 42) }
  let!(:business_directory) { LaForge::DataSource.create!(key: 'business_directory', precedence: 43) }
  let!(:map_editor) { LaForge::DataSource.create!(key: 'map_editor', precedence: 44) }

  let(:north_place) { Place.create!(name: 'Harbor Building', region: 'north') }
  let(:south_place) { Place.create!(name: 'Harbor Building', region: 'south') }

  def record_names(place)
    { cadastre => 'From Cadastre', business_directory => 'From Business Directory', map_editor => 'From Map Editor' }.each do |source, name|
      place.record_data_entries({ name: name }, source)
    end
    place.save!
  end

  def forged_name(place) = place.reload.tap(&:forge!).reload.name
  def order_of(place) = place.reload.precedence_order(attribute: :name).first(3).map { |item| [item[:source], item[:level], item[:ruleset]] }

  describe 'choosing a ruleset' do
    before do
      [north_place, south_place].each { |place| record_names(place) }
      Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
    end

    it 'ranks by the base rules without a selector, whatever rulesets are in use' do
      expect(forged_name(north_place)).to eq('From Map Editor')
      expect(order_of(north_place).first).to eq([map_editor, :global, nil])
    end

    it "lists an inactive source in a ruleset's precedence order with include_inactive:, for the model and for a record ranking by that ruleset" do
      LaForge.ruleset_selector = :region
      cadastre.update!(active: false)

      expect(Place.precedence_order(attribute: :name, ruleset: 'north', include_inactive: true).first.values_at(:source, :level, :ruleset)).to eq([cadastre, :model_attribute, 'north'])
      expect(Place.precedence_order(attribute: :name, ruleset: 'north').map { |item| item[:source] }).not_to include(cadastre)
      expect(north_place.reload.precedence_order(attribute: :name, include_inactive: true).first.values_at(:source, :level, :ruleset)).to eq([cadastre, :model_attribute, 'north'])
      expect(order_of(north_place).first).to eq([map_editor, :global, 'north'])
      expect(forged_name(north_place)).to eq('From Map Editor')
    end

    # A regression guard: the sources are cached once for every ruleset, as each ruleset's rules are cached apart
    it "gives each record and the model the precedence order of its own ruleset inside LaForge.with_precedence_cache" do
      LaForge.ruleset_selector = :region
      [north_place, south_place].each(&:reload)
      first_three = ->(order) { order.first(3).map { |item| [item[:source], item[:level], item[:ruleset]] } }

      LaForge.with_precedence_cache do
        2.times do
          expect(first_three.call(north_place.precedence_order(attribute: :name))).to eq([[cadastre, :model_attribute, 'north'], [map_editor, :global, 'north'], [business_directory, :global, 'north']])
          expect(first_three.call(south_place.precedence_order(attribute: :name))).to eq([[map_editor, :global, nil], [business_directory, :global, nil], [cadastre, :global, nil]])
          expect(first_three.call(Place.precedence_order(attribute: :name, ruleset: 'north')).first).to eq([cadastre, :model_attribute, 'north'])
          expect(first_three.call(Place.precedence_order(attribute: :name)).first).to eq([map_editor, :global, nil])
        end
      end
    end

    it 'chooses a ruleset with the app-wide selector, a method name or a Proc given the record' do
      LaForge.ruleset_selector = :region
      expect(forged_name(north_place)).to eq('From Cadastre')
      expect(order_of(north_place)).to eq([[cadastre, :model_attribute, 'north'], [map_editor, :global, 'north'], [business_directory, :global, 'north']])
      expect(forged_name(south_place)).to eq('From Map Editor') # south has no rules, so its places rank by the base rules

      LaForge.ruleset_selector = ->(place) { place.region == 'south' ? :north : nil }
      expect(forged_name(south_place)).to eq('From Cadastre') # a Symbol is turned into a String
      expect(forged_name(north_place)).to eq('From Map Editor') # nil chooses the base rules
    end

    it "returns the resolved entry and source by the record's ruleset, raising for a tracked association" do
      LaForge.ruleset_selector = :region
      north_place.record_data_entries({ place_categories: [{ category_id: Category.create!(name: 'Café').id }] }, cadastre)
      north_place.save!

      expect(north_place.reload.resolved_source(:name)).to eq(cadastre)
      expect(north_place.resolved_entry(:name)).to have_attributes(value: 'From Cadastre')
      expect(north_place.resolved_entries.keys).to eq(['name']) # leaving out the tracked association
      expect(south_place.reload.resolved_source(:name)).to eq(map_editor)
      expect { north_place.resolved_entries(attributes: %i[name place_categories]) }.to raise_error(ArgumentError, /Place#place_categories is a tracked association/)
      expect { north_place.resolved_source(:place_categories) }.to raise_error(ArgumentError, /Place#place_categories is a tracked association, whose membership is decided member by member\. Ask which sources decide a member with member_sources\(:place_categories, \.\.\.\)/)
    end

    it "ranks a record's order for every attribute above its ruleset's rules, returning no ruleset for it" do
      LaForge.ruleset_selector = :region
      north_place.update_precedence_order([business_directory])
      north_place.save!

      expect(forged_name(north_place)).to eq('From Business Directory')
      expect(order_of(north_place)).to eq([[business_directory, :record, nil], [cadastre, :model_attribute, 'north'], [map_editor, :global, 'north']])
      expect(north_place.precedence_order.first(2).map { |item| item.values_at(:source, :level, :ruleset) }).to eq([[business_directory, :record, nil], [map_editor, :global, 'north']])
    end

    it "keeps ranking by the ruleset a forge selected when the record's order for every attribute changes inside it" do
      LaForge.ruleset_selector = :region
      north_place.update_precedence_order([map_editor])
      north_place.save!
      north_place.laforge.with_current_ruleset do
        north_place.update_precedence_order(nil)
        expect(north_place.laforge.resolved_source(:name)).to eq(cadastre) # the record's own rules apply as they are now
      end
    end

    it "uses a model's own selector in place of the app-wide one, and false for the base rules" do
      LaForge.ruleset_selector = ->(_record) { 'north' }
      stub_const('RegionalPlace', Class.new(ActiveRecord::Base))
      RegionalPlace.table_name = 'places'
      RegionalPlace.laforged(ruleset_selector: ->(place) { place.region == 'south' ? 'north' : '' })
      stub_const('BasePlace', Class.new(ActiveRecord::Base))
      BasePlace.table_name = 'places'
      BasePlace.laforged(ruleset_selector: false)
      RegionalPlace.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')

      regional = RegionalPlace.find(south_place.id)
      record_names(regional)
      expect(forged_name(regional)).to eq('From Cadastre')
      expect(forged_name(RegionalPlace.find(north_place.id).tap { |place| record_names(place) })).to eq('From Map Editor') # blank chooses the base rules
      expect(forged_name(BasePlace.find(north_place.id).tap { |place| record_names(place) })).to eq('From Map Editor')
    end

    it "ranks a record's association by the ruleset its selector names at each forge of the association, without reloading" do
      LaForge.ruleset_selector = :region
      Place.update_precedence_order([cadastre], attribute: :place_categories, ruleset: 'north')
      cafe, bakery = %w[Café Bakery].map { |name| Category.create!(name: name) }
      north_place.record_data_entries({ place_categories: [{ category_id: cafe.id }] }, cadastre)
      north_place.record_data_entries({ place_categories: [{ category_id: bakery.id }] }, map_editor)
      north_place.forge_associations
      expect(north_place.place_categories.map(&:category)).to eq([cafe])

      north_place.region = 'south' # no rules there, so the base rules rank
      north_place.forge_associations
      expect(north_place.place_categories.reject(&:marked_for_destruction?).map(&:category)).to eq([bakery])
      expect(north_place.member_sources(:place_categories, category_id: bakery.id)[:membership]).to eq(map_editor)
      north_place.region = 'north' # back, without forging
      expect(north_place.member_sources(:place_categories, category_id: bakery.id)[:membership]).to be_nil # cadastre's list there leaves it out
    end

    it 'ranks a whole forge by the ruleset selected before it, even when the forge changes what the selector reads, as forge_diff previews' do
      LaForge.ruleset_selector = :region
      cafe, bakery = %w[Café Bakery].map { |name| Category.create!(name: name) }
      record_names(north_place)
      Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
      Place.update_precedence_order([cadastre], attribute: :place_categories, ruleset: 'north')
      north_place.record_data_entries({ place_categories: [{ category_id: cafe.id }] }, cadastre)
      north_place.record_data_entries({ place_categories: [{ category_id: bakery.id }], region: 'south' }, map_editor) # moves the place to south
      north_place.save!

      preview = north_place.forge_diff['place_categories']
      north_place.forge!

      expect(north_place.reload).to have_attributes(region: 'south', name: 'From Cadastre')
      expect(north_place.place_categories.map(&:category)).to eq([cafe]) # ranked by north, as the name was
      expect(preview[:added]).to eq([{ 'category_id' => cafe.id }])
    end

    it 'keeps the ruleset a forge selected when a setter it calls inspects member_sources' do
      LaForge.ruleset_selector = :region
      cafe, bakery = %w[Café Bakery].map { |name| Category.create!(name: name) }
      Place.update_precedence_order([cadastre], attribute: :place_categories, ruleset: 'north')
      north_place.record_data_entries({ place_categories: [{ category_id: cafe.id }] }, cadastre)
      north_place.record_data_entries({ place_categories: [{ category_id: bakery.id }], region: 'south' }, map_editor) # moves the place to south
      north_place.save!
      inspected = []
      north_place.define_singleton_method(:region=) do |region|
        super(region)
        inspected << member_sources(:place_categories, category_id: cafe.id)[:membership]
      end

      preview = north_place.forge_diff['place_categories']
      north_place.forge!

      expect(inspected).to eq([cadastre]) # ranked by north, the forge's ruleset
      expect(north_place.place_categories.map(&:category)).to eq([cafe])
      expect(preview[:added]).to eq([{ 'category_id' => cafe.id }])
    end

    it "evaluates each member's own selector when a tracked association's members are forged" do
      LaForge.ruleset_selector = ->(record) { record.try(:region) } # tenants have no region, so they rank by the base rules
      Tenant.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
      north_place.record_data_entries({ tenants: [{ external_id: 'T-1', name: 'Corner Café' }] }, cadastre)
      north_place.record_data_entries({ tenants: [{ external_id: 'T-1', name: 'Corner Café & Bakery' }] }, map_editor)
      north_place.forge!

      expect(Tenant.sole.name).to eq('Corner Café & Bakery')
      expect(forged_name(north_place)).to eq('From Cadastre')
    end

    it "ranks members by the rulesets that applied when the forge began, as forge_diff previews, when a member's selector reads its owner" do
      place = north_place
      LaForge.ruleset_selector = ->(record) { record.is_a?(Tenant) ? place.region : record.try(:region) } # a tenant ranks by its owner's region, as held in memory
      Tenant.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
      place.record_data_entries({ tenants: [{ name: 'Corner Café' }] }, map_editor)
      place.save!
      place.forge!
      tenant = place.tenants.sole
      place.record_data_entries({ tenants: [{ id: tenant.id, name: 'From Cadastre' }] }, cadastre)
      place.record_data_entries({ tenants: [{ id: tenant.id, name: 'From Map Editor' }], region: 'south' }, map_editor) # moves the place to south
      place.save!

      preview = place.forge_diff
      place.forge!

      expect(place.reload.region).to eq('south')
      expect(tenant.reload.name).to eq('From Cadastre') # ranked by north, the region the forge began with
      expect(preview['tenants'][:changed]).to eq([{ 'id' => tenant.id, 'name' => ['Corner Café', 'From Cadastre'] }])
    end

    it "ranks a loaded member's attributes in member_sources by the ruleset its selector names at each call" do
      LaForge.ruleset_selector = ->(record) { record.try(:unit) } # a tenant's unit selects its ruleset
      Tenant.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
      north_place.record_data_entries({ tenants: [{ external_id: 'T-1', name: 'Corner Café & Bakery' }] }, map_editor)
      north_place.forge!
      tenant = north_place.tenants.sole
      tenant.record_data_entries({ name: 'Corner Café' }, cadastre)
      tenant.save!
      expect(north_place.member_sources(:tenants, id: tenant.id)[:attributes]).to include('name' => map_editor)

      tenant.unit = 'north' # not saved or forged
      expect(north_place.member_sources(:tenants, id: tenant.id)[:attributes]).to include('name' => cadastre)
    end
  end

  describe 'forking on first write' do
    before do
      record_names(north_place)
      LaForge.ruleset_selector = :region
      Place.update_precedence_order([business_directory, cadastre]) # a base order for every attribute
    end

    it 'keeps the ranking it forked with, except for the rule written, and ignores later changes to the base rules' do
      before_fork = order_of(north_place)
      Place.update_attribute_source_precedence(:name, business_registry, 5, ruleset: 'north')
      expect(order_of(north_place)).to eq([[business_registry, :model_attribute, 'north']] + before_fork.first(2).map { |source, level, _| [source, level, 'north'] })

      Place.update_precedence_order([cadastre]) # the base rules change after the fork
      cadastre.update!(precedence: 45)
      expect(order_of(north_place).map(&:first)).to eq([business_registry, business_directory, cadastre])
      expect(forged_name(south_place.tap { |place| record_names(place) })).to eq('From Cadastre')
    end

    it "copies each base rule with its recorded_at, copies nothing when forked twice, and every write path forks first" do
      rules = ->(ruleset) { LaForge::PrecedenceRule.where(ruleset: ruleset, record_id: 0).order(:record_type, :attribute_name, :source_id).pluck(:record_type, :attribute_name, :source_id, :precedence, :recorded_at) }
      travel(1.minute) { LaForge.fork_ruleset('north') }
      copied = LaForge::PrecedenceRule.where(ruleset: 'north').count
      expect(rules.call('north')).to eq(rules.call(''))
      LaForge.fork_ruleset(:north)
      expect(LaForge::PrecedenceRule.where(ruleset: 'north').count).to eq(copied)

      { 'west' => -> { Place.update_source_precedence(cadastre, 9, ruleset: 'west') },
        'east' => -> { LaForge.update_precedence_order([cadastre], ruleset: 'east') },
        'south' => -> { LaForge.update_source_precedence(cadastre, 99, ruleset: 'south') } }.each do |ruleset, write|
        write.call
        expect(LaForge::PrecedenceRule.where(ruleset: ruleset).count).to be >= copied
      end
      expect(Place.source_precedences).to eq('' => { business_directory => 2, cadastre => 1 }) # the base rules are unchanged
      expect(LaForge::DataSource.maximum_precedence).to be < 99
    end

    it 'falls back within the ruleset when an order there is removed, never to the base rules' do
      Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
      Place.update_precedence_order([map_editor], ruleset: 'north') # the ruleset's order for every attribute
      Place.update_precedence_order([business_registry]) # the base's, which the ruleset no longer follows

      Place.update_precedence_order(nil, attribute: :name, ruleset: 'north')
      expect(forged_name(north_place)).to eq('From Map Editor')
      expect(order_of(north_place).first).to eq([map_editor, :model, 'north'])
    end

    it 'lists the rulesets in use, and resets one to the base rules' do
      Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
      LaForge.fork_ruleset('south')
      expect(LaForge.rulesets).to eq(%w[north south])
      expect(forged_name(north_place)).to eq('From Cadastre')

      LaForge.reset_ruleset('north')
      expect(LaForge.rulesets).to eq(['south'])
      expect(forged_name(north_place)).to eq('From Business Directory')
      expect(Place.source_precedences(ruleset: 'south')).to eq(Place.source_precedences)
    end
  end

  it 'caches each ruleset apart within one precedence cache block, and sees changes made in it' do
    LaForge.ruleset_selector = :region
    [north_place, south_place].each { |place| record_names(place) }
    Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
    Place.update_precedence_order([business_directory], attribute: :name, ruleset: 'south')

    LaForge.with_precedence_cache do
      expect([forged_name(north_place), forged_name(south_place)]).to eq(['From Cadastre', 'From Business Directory'])
      Place.update_precedence_order([map_editor], attribute: :name, ruleset: 'south')
      expect([forged_name(north_place), forged_name(south_place)]).to eq(['From Cadastre', 'From Map Editor'])
    end
  end

  it "ranks each ruleset by its own global order, which LaForge.update_precedence_order sets there and nowhere else, within one cache block" do
    LaForge.ruleset_selector = :region
    east_place, west_place = %w[east west].map { |region| Place.create!(name: 'Harbor Building', region: region).tap { |place| record_names(place) } }
    LaForge.update_precedence_order([cadastre], ruleset: 'east')
    LaForge.update_precedence_order([business_directory], ruleset: 'west')

    LaForge.with_precedence_cache do
      expect([forged_name(east_place), forged_name(west_place)]).to eq(['From Cadastre', 'From Business Directory'])
    end
    expect(cadastre.reload.precedence).to eq(42) # the base global order is unchanged
    expect(LaForge::DataSource.by_precedence.where(id: [cadastre, map_editor]).to_a).to eq([map_editor, cadastre])
  end

  it 'sets one global precedence with or without ruleset:, and never removes it' do
    LaForge.ruleset_selector = :region
    record_names(north_place)
    LaForge.update_source_precedence(map_editor, -5, ruleset: 'north')
    expect(forged_name(north_place)).to eq('From Business Directory')

    LaForge.update_source_precedence(business_directory, 50) # the base rules
    expect(business_directory.reload.precedence).to eq(50)
    expect { LaForge.update_source_precedence(business_directory, nil) }
      .to raise_error(ArgumentError, /a source keeps a global precedence, which keeps forging free of ties, so it cannot be removed. Pass a new number, or reorder the sources with LaForge.update_precedence_order\z/)
    expect { LaForge.update_source_precedence(map_editor, nil, ruleset: 'north') }
      .to raise_error(ArgumentError, /a source keeps a global precedence in ruleset "north".*LaForge.update_precedence_order\(..., ruleset:\); LaForge.reset_ruleset drops a whole ruleset/)
  end

  it 'gives a source created later the precedence it is given in each ruleset, and deletes its rules there when destroyed' do
    LaForge.ruleset_selector = :region
    LaForge.update_source_precedence(map_editor, -1, ruleset: 'north') # ranked low in north
    LaForge.fork_ruleset('south')
    business_registry.destroy!
    expect(LaForge::PrecedenceRule.where(source_id: business_registry.id)).to be_empty # in every ruleset

    registry = LaForge::DataSource.create!(key: 'business_registry', precedence: 0)
    placed = -> { ['', 'north', 'south'].map { |ruleset| LaForge::PrecedenceRule.global.in_ruleset(ruleset).find_by!(source: registry).precedence } }
    expect(placed.call).to eq([0, 0, 0])
    registry.update!(precedence: 41) # the base rules only
    expect(placed.call).to eq([41, 0, 0])
    north_order = north_place.reload.precedence_order(attribute: :name).map { |item| item[:source] }
    expect(north_order.index(registry)).to be < north_order.index(map_editor) # as its precedence of 0 says
  end

  it 'copies the precedence as a number into a ruleset that update_precedence_order renumbered, where it can rank differently' do
    LaForge.update_precedence_order([cadastre], ruleset: 'north') # renumbers north from the number of sources down to 1
    geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: LaForge::PrecedenceRule.global.in_ruleset('north').maximum(:precedence) + 1)
    expect(geocoder.precedence).to be < map_editor.precedence # below the four sources in the base rules
    expect(LaForge::PrecedenceRule.global.in_ruleset('north').order(precedence: :desc).first.source).to eq(geocoder) # above every source in north
  end

  it "leaves the rulesets alone when an existing source's base precedence changes, even to a number another source holds in a ruleset" do
    LaForge.update_source_precedence(map_editor, -1, ruleset: 'north')
    cadastre.update!(precedence: -1)
    expect(LaForge::PrecedenceRule.global.where(source: cadastre).pluck(:precedence)).to eq([-1])
    expect(LaForge::PrecedenceRule.global.in_ruleset('north').where(source: cadastre).pluck(:precedence)).to eq([42])
  end

  it "fails to create a source whose precedence another source holds in a ruleset, naming the ruleset, the source and how to fix it" do
    LaForge.update_source_precedence(map_editor, -1, ruleset: 'north')
    LaForge.update_source_precedence(cadastre, -1, ruleset: 'south')

    lowest, highest = LaForge::PrecedenceRule.global.unscope(where: :ruleset).pick(Arel.sql('MIN(precedence)'), Arel.sql('MAX(precedence)'))
    message = 'Precedence -1 is held by "map_editor" in ruleset "north" and "cadastre" in ruleset "south", and a new source takes the precedence it is given in every ruleset. ' \
              "Pass a precedence that is free everywhere, such as #{lowest - 1} or #{highest + 1}, or first move those sources, " \
              'as with LaForge.update_source_precedence("map_editor", ..., ruleset: "north"), or reorder with LaForge.update_precedence_order(..., ruleset:)'
    expect { LaForge::DataSource.create!(key: 'geocoder', precedence: -1) }.to raise_error(ActiveRecord::RecordInvalid, "Validation failed: #{message}")
    expect(LaForge::DataSource.exists?(key: 'geocoder')).to be(false)
    expect(LaForge::DataSource.create(key: 'geocoder', precedence: -1).errors.full_messages_for(:precedence)).to eq([message])
    expect(LaForge::DataSource.new(key: 'geocoder', precedence: -1).tap { |source| source.valid?(:import) }.errors.full_messages_for(:precedence)).to eq([message]) # in a custom validation context too
    expect(LaForge::DataSource.create(key: 'geocoder', precedence: 42).errors[:precedence]).to include('has already been taken', a_string_starting_with('42 is held by "cadastre" in ruleset "north"'))

    geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: -2)
    expect(LaForge::PrecedenceRule.where(source: geocoder).pluck(:ruleset, :precedence)).to contain_exactly(['', -2], ['north', -2], ['south', -2])
  end

  it 'writes nothing for a source saved without validation whose precedence another source holds in a ruleset' do
    LaForge.update_source_precedence(map_editor, -1, ruleset: 'north')
    geocoder = LaForge::DataSource.new(key: 'geocoder', precedence: -1)
    expect { geocoder.save(validate: false) }.to raise_error(ArgumentError, /\APrecedence -1 is held by "map_editor" in ruleset "north", .* first move that source, as with LaForge.update_source_precedence\("map_editor", \.\.\., ruleset: "north"\)/)
    expect(LaForge::DataSource.exists?(key: 'geocoder')).to be(false)
    expect(LaForge::PrecedenceRule.where(precedence: -1).pluck(:source_id)).to eq([map_editor.id])
  end

  it 'gives a source saved without a global precedence none in a ruleset either' do
    LaForge.fork_ruleset('north')
    unranked = LaForge::DataSource.new(key: 'geocoder').tap { |source| source.save!(validate: false) }
    expect(LaForge::PrecedenceRule.where(source: unranked)).to be_empty
  end

  it 'forgets a fork or a reset that rolls back, inside one precedence cache block' do
    LaForge.ruleset_selector = :region
    record_names(north_place)
    Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'south')

    LaForge.with_precedence_cache do
      ActiveRecord::Base.transaction do
        LaForge.fork_ruleset('north')
        expect(order_of(north_place).first).to eq([map_editor, :global, 'north'])
        raise ActiveRecord::Rollback
      end
      expect(order_of(north_place).first).to eq([map_editor, :global, nil])

      south_place.tap { |place| record_names(place) }
      ActiveRecord::Base.transaction do
        LaForge.reset_ruleset('south')
        expect(forged_name(south_place)).to eq('From Map Editor')
        raise ActiveRecord::Rollback
      end
      expect(forged_name(south_place)).to eq('From Cadastre')
    end
  end

  it 'selects the ruleset a value names with surrounding whitespace, as the methods that write rules store it' do
    LaForge.ruleset_selector = :region
    spaced_place = Place.create!(name: 'Harbor Building', region: ' north ').tap { |place| record_names(place) }
    Place.update_precedence_order([cadastre], attribute: :name, ruleset: spaced_place.region)

    expect(LaForge.rulesets).to eq(['north'])
    expect(forged_name(spaced_place)).to eq('From Cadastre')
  end

  it 'treats rulesets whose names differ only in case as distinct' do
    LaForge.ruleset_selector = :region
    upper_place = Place.create!(name: 'Harbor Building', region: 'North').tap { |place| record_names(place) }
    record_names(north_place)
    LaForge.fork_ruleset('North')
    LaForge.fork_ruleset('north')
    Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')

    expect(LaForge.rulesets).to eq(%w[North north])
    expect(LaForge::PrecedenceRule.where(ruleset: 'north').pluck(:ruleset).uniq).to eq(['north'])
    expect([forged_name(north_place), forged_name(upper_place)]).to eq(['From Cadastre', 'From Map Editor'])

    archive = LaForge::DataSource.create!(key: 'map_archive', precedence: LaForge::DataSource.maximum_precedence + 1)
    expect(%w[North north].map { |ruleset| LaForge::PrecedenceRule.global.in_ruleset(ruleset).find_by!(source: archive).precedence }).to eq([archive.precedence] * 2)
  end

  context 'when the migration changes the schema' do
    self.use_transactional_tests = false # MySQL commits a schema change at once

    def migration(template_name, migration_class_name)
      migration_version = "[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
      template = File.read(File.expand_path("../../lib/generators/laforge/templates/#{template_name}.rb.tt", __dir__))
      Module.new.tap { |namespace| namespace.module_eval(ERB.new(template).result(binding)) }.const_get(migration_class_name)
    end

    # The migration that came after this one, which is taken down first and put back after, as an upgrade runs them
    let(:member_precedence_migration) { migration('member_precedence_migration', 'AddMemberKeyToLaforgePrecedenceRules') }

    it 'adds the ruleset column and indexes with the generated migration, and takes them away again' do
      migration = migration('rulesets_migration', 'AddRulesetToLaforgePrecedenceRules')
      indexes = -> { ActiveRecord::Base.connection.indexes(:laforge_precedence_rules).to_h { |index| [index.name, index.columns] } }
      LaForge.fork_ruleset('north')
      ActiveRecord::Migration.suppress_messages { member_precedence_migration.migrate(:down) }

      ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
      LaForge::PrecedenceRule.reset_column_information
      expect(LaForge::PrecedenceRule.column_names).not_to include('ruleset')
      expect(indexes.call['index_laforge_precedence_rules_on_scope_and_source']).to eq(%w[record_type record_id attribute_name source_id])

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      LaForge::PrecedenceRule.reset_column_information
      expect(indexes.call).to include('index_laforge_precedence_rules_on_scope_and_source' => %w[record_type record_id attribute_name source_id ruleset],
                                      'index_laforge_precedence_rules_on_ruleset_and_global_precedence' => %w[ruleset global_precedence])
      ruleset_column = LaForge::PrecedenceRule.columns_hash['ruleset']
      expect([ruleset_column.collation, ruleset_column.null, ruleset_column.default]).to eq(['utf8mb4_bin', false, ''])
      expect(LaForge.rulesets).to be_empty # going down deleted them
    ensure # puts back what a failure left down, in order, so the schema the other specs need is back
      columns = -> { LaForge::PrecedenceRule.tap(&:reset_column_information).column_names }
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } unless columns.call.include?('ruleset')
      ActiveRecord::Migration.suppress_messages { member_precedence_migration.migrate(:up) } unless columns.call.include?('member_key')
      LaForge::PrecedenceRule.reset_column_information
    end
  end

  it 'raises, saying what to pass, for a ruleset or selector it cannot use' do
    expect { Place.update_precedence_order([cadastre], ruleset: 5) }.to raise_error(ArgumentError, /Place.update_precedence_order: ruleset: must be a String or Symbol naming the ruleset, or nil for the base rules, not Integer 5/)
    expect { LaForge.fork_ruleset('x' * 101) }.to raise_error(ArgumentError, /is longer than 100 characters/)
    expect { LaForge.fork_ruleset(nil) }.to raise_error(ArgumentError, /LaForge.fork_ruleset: pass the name of a ruleset; the base rules are not one/)
    expect { north_place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north') }
      .to raise_error(ArgumentError, /Place#update_precedence_order sets this record's own rules, which apply whatever its ruleset, so it takes no ruleset:. Leave it out, or set the rule for every record in the ruleset with Place.update_precedence_order\(..., ruleset:\)/)
    expect { north_place.update_attribute_source_precedence(:name, cadastre, 5, ruleset: 'north') }.to raise_error(ArgumentError, /Place#update_attribute_source_precedence sets this record's own rules/)
    expect { north_place.update_precedence_order([cadastre], ruleset: 'north') }.to raise_error(ArgumentError, /Place#update_precedence_order sets this record's own rules/)
    expect { north_place.update_source_precedence(cadastre, 5, ruleset: 'north') }
      .to raise_error(ArgumentError, /Place#update_source_precedence sets this record's own rules, which apply whatever its ruleset, so it takes no ruleset:. Leave it out, or set the rule for every record in the ruleset with Place.update_source_precedence\(..., ruleset:\)/)
    expect { LaForge.ruleset_selector = 'region' }.to raise_error(ArgumentError, /LaForge.ruleset_selector = takes a method name \(Symbol\) or a Proc given the record, or nil, not String "region"/)
    expect { Class.new(ActiveRecord::Base) { self.table_name = 'places'; def self.name = 'OtherPlace' }.laforged(ruleset_selector: 'region') }
      .to raise_error(ArgumentError, /OtherPlace laforged ruleset_selector: takes a method name \(Symbol\) or a Proc given the record, false for the base rules, or nil/)
    expect { LaForge::PrecedenceRule.create!(record_type: 'Place', source: cadastre, precedence: 1, ruleset: 'west') }
      .to raise_error(ArgumentError, /Ruleset "west" has no rules yet, and its first rule copies the base rules into it. Write it with Model.update_precedence_order\(..., ruleset:\)/)

    LaForge.ruleset_selector = :district
    record_names(north_place)
    expect { north_place.forge! }.to raise_error(ArgumentError, /LaForge.ruleset_selector names :district, which Place does not respond to. Define Place#district, or give Place a selector of its own with `laforged ruleset_selector:`/)
  end

  it 'raises for an update that moves a rule into a ruleset not in use, or puts a rule on one record in a ruleset' do
    Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
    north_place.update_precedence_order([cadastre], attribute: :name)
    north_place.save!
    Place.update_attribute_source_precedence(:street, cadastre, 3)
    record_rule = LaForge::PrecedenceRule.for_records(Place).find_by!(record_id: north_place.id, source: cadastre)
    base_rule = LaForge::PrecedenceRule.for_model(Place).find_by!(attribute_name: 'street', source: cadastre)
    north_rule = LaForge::PrecedenceRule.for_model(Place).in_ruleset('north').find_by!(source: cadastre)

    expect { record_rule.update!(ruleset: 'north') }.to raise_error(ArgumentError, /A precedence rule on one record belongs to the base rules, not ruleset "north"/)
    expect { north_rule.update!(record_id: north_place.id) }.to raise_error(ArgumentError, /A precedence rule on one record belongs to the base rules, not ruleset "north"/)
    expect { base_rule.update!(ruleset: 'west') }.to raise_error(ArgumentError, /Ruleset "west" has no rules yet/)
    expect(LaForge::PrecedenceRule.where(id: [record_rule, base_rule, north_rule]).pluck(:ruleset, :record_id)).to contain_exactly(['', north_place.id], ['', 0], ['north', 0])

    north_rule.reload.update!(precedence: 7) # an update leaving the ruleset and record alone, as LaForge's own are
    expect(north_rule.reload.precedence).to eq(7)
  end
end
