require 'spec_helper'

# A place's tenants, which the business directory lists. The cadastre, a lower precedence source, excludes some of
# them, and the map editor outranks both. A precedence order for one tenant ranks the member lists deciding that
# tenant's membership alone.
describe 'Precedence order for one member' do
  include ActiveSupport::Testing::TimeHelpers

  let!(:cadastre) { LaForge::DataSource.create!(key: 'cadastre', precedence: 21) }
  let!(:business_directory) { LaForge::DataSource.create!(key: 'business_directory', precedence: 22) }
  let!(:map_editor) { LaForge::DataSource.create!(key: 'map_editor', precedence: 23) }

  let(:place) { Place.create!(name: 'Harbor Building') }
  let!(:cafe) { listed_tenant('cafe', 'Corner Café') }
  let!(:books) { listed_tenant('books', 'Harbor Books') }

  def listed_tenant(external_id, name)
    place.record_data_entries({ tenants: [{ external_id: external_id, name: name }] }, business_directory, mode: :edit)
    place.forge!
    Tenant.find_by!(external_id: external_id)
  end

  def excluded_by_cadastre(*tenants)
    place.record_data_entries({ tenants: { exclude: tenants } }, cadastre, mode: :edit)
  end

  def member_rules = LaForge::PrecedenceRule.where(record_type: 'Place', record_id: place.id).where.not(member_key: '')

  def with_events
    events = []
    subscription = ActiveSupport::Notifications.subscribe(LaForge::PrecedenceRule::CHANGED) { |*, payload| events << payload.except(:rule) }
    yield
    events
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  describe 'deciding membership' do
    before { excluded_by_cadastre(cafe, books) } # the business directory outranks the cadastre, so both stay

    it 'leaves both to the business directory without an order for one of them' do
      place.forge!
      expect(place.reload.tenants).to contain_exactly(cafe, books)
    end

    it "ranks the member lists for that member alone, leaving the other members to the association's order" do
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      place.forge!

      expect(place.reload.tenants).to eq([cafe])
      expect(Tenant.where(id: books.id)).not_to exist
    end

    it "takes the member's key hash, ranks it above the owner's order for the association, and saves it with the owner" do
      place.update_precedence_order([business_directory, cadastre], attribute: :tenants)
      place.update_precedence_order([cadastre], attribute: :tenants, member: { id: books.id })
      expect(member_rules).to be_empty
      place.save!

      expect(member_rules.pluck(:member_key, :source_id, :precedence)).to eq([[%({"id":#{books.id}}), cadastre.id, 1]])
      expect(place.reload.member_sources(:tenants, id: books.id)).to include(membership: nil, decided_by: cadastre, decision: :exclude, excluded_by: [cadastre])
      expect(place.member_sources(:tenants, id: cafe.id)).to include(membership: business_directory, decided_by: business_directory, decision: :include)
      expect(place.member_sources(:tenants, id: Tenant.create!(name: 'Kiosk', occupiable: place).id)).to include(membership: nil, decided_by: nil, decision: nil)
    end

    it 'returns the order for the member with its level and expiry, and leaves it out of the other readers' do
      expires_at = 1.week.from_now.round(6)
      place.update_precedence_order([cadastre], attribute: :tenants, member: books, expires_at: expires_at)
      place.save!

      order = place.reload.precedence_order(attribute: :tenants, member: books)
      expect(order.first).to eq({ source: cadastre, level: :member, precedence: 1, ruleset: nil, expires_at: expires_at })
      expect(order.drop(1).map { |item| item.slice(:level, :expires_at) }).to all(eq({ level: :global, expires_at: nil }))
      expect(place.precedence_order(attribute: :tenants).first).to include(source: map_editor, level: :global)
      expect(place.source_precedences).to eq({})
    end

    it 'falls back to the association order once its expires_at passes' do
      place.update_precedence_order([cadastre], attribute: :tenants, member: books, expires_at: 1.day.from_now)
      place.save!

      travel 2.days do
        place.reload.forge!
        expect(place.reload.tenants).to contain_exactly(cafe, books)
        expect(place.precedence_order(attribute: :tenants, member: books).first).to include(source: map_editor, level: :global, expires_at: nil)
      end
    end

    it 'removes the order with nil, and replaces it when set again' do
      place.update_precedence_order([cadastre, map_editor], attribute: :tenants, member: books)
      place.save!
      place.update_precedence_order([map_editor], attribute: :tenants, member: books)
      place.save!
      expect(member_rules.pluck(:source_id)).to eq([map_editor.id])

      place.update_precedence_order(nil, attribute: :tenants, member: books)
      place.save!
      expect(member_rules).to be_empty
    end

    it "applies whatever the owner's ruleset, as the owner's other rules do" do
      LaForge.fork_ruleset('north')
      LaForge.ruleset_selector = ->(_record) { :north }
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      expect(place.precedence_order(attribute: :tenants, member: books).first(2)).to match([include(source: cadastre, level: :member), include(ruleset: 'north')])
      place.forge!

      expect(place.reload.tenants).to eq([cafe])
    ensure
      LaForge.ruleset_selector = nil
    end

    it "is skipped with the owner's other rules where skip_record_levels skips the association" do
      LaForge.skip_record_levels = ->(record, attribute_name) { record.is_a?(Place) && attribute_name == 'tenants' }
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      place.forge!

      expect(place.reload.tenants).to contain_exactly(cafe, books)
      expect(place.precedence_order(attribute: :tenants, member: books).first).to include(source: map_editor, level: :global)
      expect(member_rules).to exist
    ensure
      LaForge.skip_record_levels = nil
    end
  end

  it "ranks the member's membership only, never its own attributes" do
    place.record_data_entries({ tenants: [{ id: books.id, name: 'Harbor Books (cadastre)' }] }, cadastre, mode: :edit)
    place.update_precedence_order([cadastre], attribute: :tenants, member: books)
    place.forge!

    expect(place.reload.member_sources(:tenants, id: books.id)).to include(membership: cadastre, listed_by: [cadastre, business_directory])
    expect(books.reload.name).to eq('Harbor Books')
    expect(books.resolved_source(:name)).to eq(business_directory)
  end

  it 'ranks the member lists of a member keyed by its columns, and keeps the order once its row is destroyed' do
    category = Category.create!(name: 'Cafes')
    place.record_data_entries({ place_categories: [{ category_id: category.id }] }, business_directory, mode: :edit)
    place.record_data_entries({ place_categories: { exclude: [{ category_id: category.id }] } }, cadastre, mode: :edit)
    place.update_precedence_order([cadastre], attribute: :place_categories, member: { category_id: category.id })
    place.forge!
    expect(place.reload.place_categories).to be_empty

    expect(member_rules.pluck(:member_key)).to eq([%({"category_id":#{category.id}})])
    place.update_precedence_order(nil, attribute: :place_categories, member: { category_id: category.id })
    place.forge!
    expect(place.reload.place_categories.map(&:category_id)).to eq([category.id])
    place.update_precedence_order([cadastre], attribute: :place_categories, member: { category_id: category.id })
    place.save!
    place.place_categories.sole.destroy!
    expect(member_rules.count).to eq(1)
  end

  it "leaves out an inactive source's member list, even where the order for the member ranks it first" do
    excluded_by_cadastre(books)
    place.update_precedence_order([business_directory, cadastre], attribute: :tenants, member: books)
    place.save!
    business_directory.update!(active: false)
    place.reload.forge!

    expect(place.reload.tenants).to eq([cafe]) # left alone, as no member list that counts names it
    expect(place.precedence_order(attribute: :tenants, member: place.tombstones(:tenants).sole, include_inactive: true).first(2).map { |item| item.slice(:source, :level) })
      .to eq([{ source: business_directory, level: :member }, { source: cadastre, level: :member }])
    expect(member_rules.count).to eq(2) # the inactive source's member list still names the books' tombstone, so the orders stay
  end

  it "reads the owner's member orders with its other rules, in one query" do
    excluded_by_cadastre(books)
    place.update_precedence_order([cadastre], attribute: :tenants, member: books)
    place.update_precedence_order([map_editor], attribute: :name)
    place.save!
    owner = Place.find(place.id)
    queries = []
    counter = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/\ASELECT `laforge_precedence_rules`\.\* .*`record_id` = #{owner.id} /) }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { owner.forge! }

    expect(queries.size).to eq(1) # loading the owner's rules; the model-wide and global rules are read as before
    expect(owner.reload.tenants).to eq([cafe])
    expect(owner.source_precedences).to eq({ 'name' => { map_editor => 1 } })
    expect(owner.member_precedence_rules.map(&:member_key_hash)).to eq([owner.tombstones(:tenants).sole.to_h])
  end

  it 'moves an order for one member to the survivor of a merge, and names its member key in a conflict' do
    category = Category.create!(name: 'Cafes')
    other = Place.create!(name: 'Harbour Building')
    [place, other].each do |owner|
      owner.record_data_entries({ place_categories: [{ category_id: category.id }] }, business_directory, mode: :edit)
      owner.forge!
    end
    place.update_precedence_order([cadastre, map_editor], attribute: :place_categories, member: { category_id: category.id })
    place.save!
    other.update_precedence_order([cadastre], attribute: :place_categories, member: { category_id: category.id })
    other.save!

    result = LaForge.merge(place, other)
    expect(result[:members_merged]).to include('place_categories' => [include(kept: place.place_categories.sole.id)])
    expect(result[:precedence_rules_conflicting]).to eq([{ attribute: 'place_categories', member_key: { 'category_id' => category.id }, source: cadastre, kept: :duplicate }])
    expect(member_rules.pluck(:member_key, :source_id, :precedence)).to contain_exactly([%({"category_id":#{category.id}}), cadastre.id, 1], [%({"category_id":#{category.id}}), map_editor.id, 1])
  end

  describe 'errors' do
    it 'raises for an expiry on a source, since membership expires only at a time' do
      expect { place.update_precedence_order([cadastre], attribute: :tenants, member: books, expires_on: map_editor) }
        .to raise_error(ArgumentError, /membership expires only at a time, so an order for one member takes expires_at: alone\. Leave out expires_on: and expires_when:/)
      expect { place.update_precedence_order([cadastre], attribute: :tenants, member: books, expires_at: 1.day.from_now, expires_on: map_editor, expires_when: :records) }
        .to raise_error(ArgumentError, /expires only at a time/)
    end

    it 'raises for a member with no id yet, saying to save it first' do
      [Tenant.new(name: 'Kiosk'), { name: 'Kiosk' }, { 'new' => 'kiosk-1' }].each do |member|
        expect { place.update_precedence_order([cadastre], attribute: :tenants, member: member) }
          .to raise_error(ArgumentError, /Place#update_precedence_order\(attribute: :tenants, member:\): the Tenant has no id yet, so no order can name it\. Save it first/)
      end
    end

    it 'raises without a tracked has_many to name the member in, naming those the owner has' do
      expect { place.update_precedence_order([cadastre], member: books) }.to raise_error(ArgumentError, /pass attribute: naming one of Place's, :place_categories, :provided_parcel_links, :tenants/)
      expect { place.update_precedence_order([cadastre], attribute: :name, member: books) }.to raise_error(ArgumentError, /member: names one member of a tracked has_many/)
      expect { place.update_precedence_order([cadastre], attribute: :marker, member: {}) }.to raise_error(ArgumentError, /A has_one is ranked as a whole with attribute: alone/)
      expect { place.precedence_order(member: books) }.to raise_error(ArgumentError, /Place#precedence_order: member: names one member/)
    end

    it "raises for a member of another owner, whose order would rank nothing" do
      other_tenant = Place.create!(name: 'Pier Building').tenants.create!(name: 'Kiosk')
      expect { place.update_precedence_order([cadastre], attribute: :tenants, member: other_tenant) }
        .to raise_error(ArgumentError, /Place#update_precedence_order\(attribute: :tenants, member:\): Tenant #{other_tenant.id} is not one of Place #{place.id}'s tenants, so the order would rank nothing/)
    end

    it 'raises for a member key longer than a rule stores, saying to order the whole association' do
      tenant = Tenant.create!(name: 'Kiosk')
      expect { tenant.update_precedence_order([cadastre], attribute: :opening_hours, member: { day: 10**160 }) }
        .to raise_error(ArgumentError, /characters as JSON, longer than the 150 a precedence rule stores, so set the order for the whole association with attribute: alone/)
    end

    it 'raises for a ruleset, as for every rule on one record' do
      expect { place.update_precedence_order([cadastre], attribute: :tenants, member: books, ruleset: 'north') }.to raise_error(ArgumentError, /takes no ruleset:/)
    end

    it 'raises for a rule on one member saved by hand that expires on a source or names no one record' do
      rule = LaForge::PrecedenceRule.new(record_type: 'Place', record_id: place.id, attribute_name: 'tenants', member_key: %({"id":#{books.id}}), source: cadastre, precedence: 1)
      expect { rule.tap { |unsaved| unsaved.expires_on_source_id = map_editor.id }.save! }.to raise_error(ArgumentError, /expires only at a time/)
      expect { LaForge::PrecedenceRule.new(record_type: 'Place', attribute_name: 'tenants', member_key: '{"id":1}', source: cadastre, precedence: 1).save! }
        .to raise_error(ArgumentError, /belongs to one record and one tracked association/)
    end
  end

  describe 'when the member is destroyed' do
    before { excluded_by_cadastre(books) }

    it 'names the order by the tombstone, so the exclusion keeps its rank when a lower precedence source lists the member again' do
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      place.forge!
      tombstone = place.reload.tombstones(:tenants).sole
      expect(member_rules.sole.member_key_hash).to eq(tombstone.to_h)

      place.record_data_entries({ tenants: [{ external_id: 'books-2', name: 'Harbor Books' }] }, business_directory, mode: :edit)
      expect(LaForge.resolved_tombstone(Tenant.new(name: 'Harbor Books', occupiable: place), business_directory)&.to_h).to eq(tombstone.to_h)
      place.forge!
      expect(place.reload.tenants).to eq([cafe])
    end

    it 'resolves the tombstone as the forge does when several sources exclude the member and the order ranks a lower one first' do
      place.record_data_entries({ tenants: { exclude: [books] } }, map_editor, mode: :edit)
      place.forge! # each excluding list holds the same tombstone
      tombstone = place.reload.tombstones(:tenants).sole
      place.update_precedence_order([cadastre, business_directory], attribute: :tenants, member: tombstone)
      place.save!

      place.record_data_entries({ tenants: [{ external_id: 'books-2', name: 'Harbor Books' }] }, business_directory, mode: :edit)
      expect(LaForge.resolved_tombstone(Tenant.new(name: 'Harbor Books', occupiable: place), business_directory)&.to_h).to eq(tombstone.to_h)
      place.forge!
      expect(place.reload.tenants).to eq([cafe])
    end

    it 'adds the member back when the business directory lists it again, without the order' do
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      place.forge!
      place.update_precedence_order(nil, attribute: :tenants, member: place.reload.tombstones(:tenants).sole)
      place.record_data_entries({ tenants: [{ external_id: 'books-2', name: 'Harbor Books' }] }, business_directory, mode: :edit)
      place.forge!
      expect(place.reload.tenants.map(&:name)).to contain_exactly('Corner Café', 'Harbor Books')
    end

    it 'names the order by the new id when the forge builds the member for its tombstone again' do
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      place.forge!
      tombstone = place.reload.tombstones(:tenants).sole

      place.update_precedence_order([business_directory], attribute: :tenants, member: tombstone)
      place.record_data_entries({ tenants: [{ external_id: 'books-2', name: 'Harbor Books' }] }, business_directory, mode: :edit)
      place.forge!
      built = Tenant.find_by!(name: 'Harbor Books')
      expect(member_rules.pluck(:member_key, :source_id)).to eq([[%({"id":#{built.id}}), business_directory.id]])
    end

    it 'keeps the order of a member the application destroys while an exclusion of it stays, named by its tombstone' do
      place.update_precedence_order([map_editor], attribute: :tenants, member: books)
      place.forge!
      books.destroy!

      tombstone = place.reload.tombstones(:tenants).sole
      expect(member_rules.sole.member_key_hash).to eq(tombstone.to_h)
    end

    it 'destroys the order of a member no member list names once it is gone, so a row that takes its id is not ranked by it' do
      place.update_precedence_order([map_editor], attribute: :tenants, member: cafe)
      place.save!
      events = with_events { cafe.destroy! }

      expect(member_rules).to be_empty
      expect(events).to contain_exactly(include(member_key: { 'id' => cafe.id }, destroyed: true))
    end

    it 'destroys the order of a member a forge removes when no member list names it after' do
      place.update_precedence_order([map_editor], attribute: :tenants, member: cafe)
      place.record_data_entries({ tenants: { forget: [cafe] } }, business_directory, mode: :edit) # withdraws it
      place.forge!

      expect(Tenant.where(id: cafe.id)).not_to exist
      expect(member_rules).to be_empty
    end

    it 'keeps the order of a member a later forge keeps before the save, and ranks the member by it' do
      place.update_precedence_order([cadastre], attribute: :tenants, member: cafe)
      place.save!
      place.record_data_entries({ tenants: { forget: [cafe] } }, business_directory, mode: :edit)
      place.forge
      place.record_data_entries({ tenants: { exclude: [cafe] } }, map_editor, mode: :edit)
      place.record_data_entries({ tenants: [{ id: cafe.id }] }, cadastre, mode: :edit)
      place.forge # the order ranks the cadastre's list first, above the map editor's exclusion
      place.save!

      expect(place.reload.tenants).to include(cafe)
      expect(member_rules.map(&:member_key_hash)).to eq([{ 'id' => cafe.id }])
    end

    it "gives the owner's loaded orders their member keys back when the destroy rolls back" do
      place.update_precedence_order([map_editor], attribute: :tenants, member: books)
      place.update_precedence_order([map_editor], attribute: :tenants, member: cafe)
      place.save!
      ActiveRecord::Base.transaction do
        place.tenants.find(books.id).destroy! # entombed, so its order is renamed
        place.tenants.find(cafe.id).destroy! # no member list names it after, so its order goes
        raise ActiveRecord::Rollback
      end

      expect(place.member_precedence_rules.map(&:member_key_hash)).to contain_exactly({ 'id' => books.id }, { 'id' => cafe.id })
      expect(place.member_precedence_rules).to all(have_attributes(changed?: false, marked_for_destruction?: false, destroyed?: false))
      expect(member_rules.map(&:member_key_hash)).to contain_exactly({ 'id' => books.id }, { 'id' => cafe.id })
    end

    it "gives an order with unsaved changes its member key and expiry back when the destroy rolls back, for the owner's save to write" do
      place.update_precedence_order([map_editor], attribute: :tenants, member: books)
      place.save!
      expires_at = 1.day.from_now.change(usec: 0)
      place.update_precedence_order([map_editor], attribute: :tenants, member: books, expires_at: expires_at)
      ActiveRecord::Base.transaction do
        place.tenants.find(books.id).destroy!
        raise ActiveRecord::Rollback
      end

      expect(place.member_precedence_rules.sole).to have_attributes(member_key_hash: { 'id' => books.id }, expires_at: expires_at, marked_for_destruction?: false)
      place.save!
      expect(member_rules.sole).to have_attributes(member_key_hash: { 'id' => books.id }, expires_at: expires_at)
    end

    it 'goes with the owner, publishing nothing' do
      place.update_precedence_order([cadastre], attribute: :tenants, member: books)
      place.save!
      events = with_events { place.destroy! }

      expect(member_rules).to be_empty
      expect(events).to be_empty
    end
  end

  describe LaForge::PrecedenceRule::CHANGED do
    it 'is published when a rule on one member is created, changes its precedence or expiry, and is destroyed' do
      expires_at = 1.week.from_now.round(6)
      events = with_events do
        place.update_precedence_order([cadastre], attribute: :tenants, member: books, expires_at: expires_at)
        place.save!
        place.update_precedence_order([cadastre], attribute: :tenants, member: books, expires_at: expires_at)
        place.save! # unchanged, so nothing
        place.update_precedence_order([cadastre], attribute: :tenants, member: books)
        place.save!
        place.update_precedence_order(nil, attribute: :tenants, member: books)
        place.save!
      end

      common = { record_type: 'Place', record_id: place.id, attribute_name: 'tenants', member_key: { 'id' => books.id }, source_id: cadastre.id, ruleset: nil, level: :member,
                 expires_on_source_id: nil, expires_when: 'changes' }
      expect(events).to eq([common.merge(precedence_was: nil, precedence: 1, destroyed: false, expires_at: expires_at),
                            common.merge(precedence_was: 1, precedence: 1, destroyed: false, expires_at: nil),
                            common.merge(precedence_was: 1, precedence: nil, destroyed: true, expires_at: nil)])
    end

    it 'is published for an expiry on a source that fires, so an application can give a related rule the same expires_at' do
      place.record_data_entries({ name: 'Harbor Building' }, cadastre)
      place.update_attribute_source_precedence(:name, map_editor, 5, expires_on: cadastre)
      events = with_events do
        place.record_data_entries({ name: 'Harbour Building' }, cadastre)
        place.save!
      end

      fired = events.sole
      expect(fired).to include(attribute_name: 'name', member_key: nil, level: :record_attribute, source_id: map_editor.id, expires_on_source_id: cadastre.id)
      expect(fired[:expires_at]).to be_present

      place.update_precedence_order([map_editor], attribute: :tenants, member: books, expires_at: fired[:expires_at])
      place.save!
      expect(member_rules.sole.expires_at).to eq(fired[:expires_at])
    end

    it "runs the README's subscriber, which gives the owner's order for the member the expiry the member's own order gets" do
      subscription = ActiveSupport::Notifications.subscribe(LaForge::PrecedenceRule::CHANGED) do |*, payload|
        next unless payload[:record_type] == 'Tenant' && payload[:expires_at] && !payload[:destroyed]

        tenant = Tenant.find(payload[:record_id])
        place = tenant.occupiable
        place.update_precedence_order([cadastre], attribute: :tenants, member: tenant, expires_at: payload[:expires_at])
        place.save!
      end
      books.record_data_entries({ name: 'Harbor Books' }, cadastre)
      books.update_attribute_source_precedence(:name, map_editor, 5, expires_on: cadastre)
      expect(member_rules).to be_empty

      books.record_data_entries({ name: 'Harbour Books' }, cadastre) # differs, so the map editor's precedence expires
      books.save!

      expires_at = books.reload.precedence_rules.sole.expires_at
      expect(expires_at).to be_present
      expect(member_rules.pluck(:member_key, :source_id, :expires_at)).to eq([[%({"id":#{books.id}}), cadastre.id, expires_at]])
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it 'names the level and ruleset of model-wide and global rules, and is not published when the transaction rolls back' do
      events = with_events do
        Place.update_precedence_order([cadastre], attribute: :name, ruleset: 'north')
        ActiveRecord::Base.transaction do
          place.update_precedence_order([cadastre], attribute: :tenants, member: books)
          place.save!
          raise ActiveRecord::Rollback
        end
      end

      expect(events).to include(include(record_type: 'Place', record_id: 0, attribute_name: 'name', member_key: nil, level: :model_attribute, ruleset: 'north', source_id: cadastre.id))
      expect(events.map { |event| event[:level] }).not_to include(:member)
    end
  end
end
