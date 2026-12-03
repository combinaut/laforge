require 'spec_helper'

# The business directory stops providing a place, or some of its tenants. The cadastre, a lower precedence source,
# provides some of the same values.
describe 'Withdrawing or expiring a source' do
  include ActiveSupport::Testing::TimeHelpers

  let!(:cadastre) { LaForge::DataSource.create!(key: 'cadastre', precedence: 21) }
  let!(:business_directory) { LaForge::DataSource.create!(key: 'business_directory', precedence: 22) }

  let(:place) { Place.create!(name: 'Harbor Building') }

  def directory_entries(record) = LaForge::DataEntry.where(record: record, source_id: business_directory.id)
  def loaded(tenant) = place.tenants.find { |member| member.id == tenant.id }

  def sql_statements
    statements = []
    counter = ->(*, payload) { statements << payload[:sql] unless payload[:name] == 'SCHEMA' }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { yield }
    statements
  end

  # A place whose tenants and their opening hours the business directory lists, and whose cafe the cadastre lists too,
  # naming it and giving its Tuesday and Wednesday hours
  shared_context 'with tenants' do
    let(:cadastre_mode) { :edit }
    let!(:cafe) do
      place.record_data_entries({ tenants: [{ external_id: 'cafe', name: 'Corner Café', unit: '1A', street: '1 Quay', postcode: 'H1',
                                              opening_hours: [{ day: 1, opens_at: '08:00' }, { day: 2, opens_at: '09:00' }, { day: 3, opens_at: '10:00' }] },
                                            { external_id: 'books', name: 'Harbor Books', unit: '2B' }] }, business_directory, mode: :edit)
      place.forge!
      Tenant.find_by!(external_id: 'cafe')
    end
    let!(:books) { Tenant.find_by!(external_id: 'books') }

    before do
      place.record_data_entries({ tenants: [{ id: cafe.id, name: 'Corner Cafe (cadastre)', opening_hours: [{ day: 2 }, { day: 3, opens_at: '10:30' }] }] }, cadastre, mode: :edit)
      place.forge!
      place.reload
    end

    def day(number) = cafe.reload.opening_hours.find_by(day: number)
  end

  describe 'withdraw_source' do
    before do
      place.record_data_entries({ name: 'Harbor Building (cadastre)' }, cadastre)
      place.record_data_entries({ name: 'Harbor Building', region: 'north' }, business_directory)
      place.forge!
    end

    it "writes nothing until the record's save" do
      place.withdraw_source(business_directory)
      expect(directory_entries(place).count).to eq(2)
      expect(place.reload.region).to eq('north') # reloading drops the withdrawal
      expect(directory_entries(place).count).to eq(2)
    end

    it 'falls back to the other sources at the forge it is saved with, and keeps a value no other source provides' do
      place.forge! { place.withdraw_source(business_directory) }
      expect(place.reload).to have_attributes(name: 'Harbor Building (cadastre)', region: 'north')
      expect(directory_entries(place)).to be_empty
    end

    it 'returns nil' do
      expect(place.withdraw_source(business_directory)).to be_nil
    end
  end

  describe 'withdraw_source with members' do
    include_context 'with tenants'

    it 'loads no member, leaving them to the forge' do
      place.withdraw_source(business_directory)
      expect(place.tenants).not_to be_loaded
    end

    it 'removes the members only it listed and falls back on the others, down every level, at one forge and save' do
      place.forge! { place.withdraw_source(business_directory) }
      expect(Tenant.exists?(books.id)).to be(false)
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
      expect([day(1), day(2).opens_at, day(3).opens_at]).to eq([nil, '09:00', '10:30'])
      expect(directory_entries(cafe)).to be_empty
      expect(LaForge::DataEntry.where(record: cafe.opening_hours, source_id: business_directory.id)).to be_empty
    end

    it 'does the same when the members were loaded before the call' do
      place.tenants.each { |tenant| tenant.opening_hours.load }
      place.forge! { place.withdraw_source(business_directory) }
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
      expect(LaForge::DataEntry.where(record: cafe.opening_hours, source_id: business_directory.id)).to be_empty
    end

    it "deletes the members' entries in one statement on the owner's save, publishing CHANGED for each" do
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload[:entry].id if payload[:destroyed] }
      place.withdraw_source(business_directory)
      place.forge
      member_entry_ids = LaForge::DataEntry.where(record: [cafe, *cafe.opening_hours.where(day: [2, 3])], source_id: business_directory.id).ids # Monday's hours go with their row
      deletes = sql_statements { place.save! }.grep(/\ADELETE FROM `laforge_data_entries`/)
      expect(deletes.grep(/`id` IN/).sole).to include(*member_entry_ids.map(&:to_s))
      expect(deletes.grep(/`id` = (#{member_entry_ids.join('|')})\b/)).to be_empty
      expect(events.tally.slice(*member_entry_ids)).to eq(member_entry_ids.index_with(1))
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "deletes them on a later save when the owner's save fails, once" do
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload[:entry].id if payload[:destroyed] }
      place.withdraw_source(business_directory)
      place.forge
      loaded(cafe).status = nil # NOT NULL, and no validation catches it
      expect { place.save! }.to raise_error(ActiveRecord::NotNullViolation)
      expect(directory_entries(cafe).count).to eq(6)

      loaded(cafe).status = 'open'
      place.save!
      expect(directory_entries(cafe)).to be_empty
      expect(LaForge::DataEntry.where(record: cafe.opening_hours, source_id: business_directory.id)).to be_empty
      expect(events.tally.values).to all(eq(1))
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end
  end

  describe "the owner's forge_diff" do
    include_context 'with tenants'

    def changed(diff, tenant) = diff['tenants'][:changed].find { |member| member['id'] == tenant.id }

    # What the forge changes on the cafe once the business directory is withdrawn from it: its name falls back to the
    # cadastre's, Monday's hours, which only the business directory listed, go, and Wednesday's fall back too
    let(:cafe_withdrawn) do
      { 'id' => cafe.id, 'name' => ['Corner Café', 'Corner Cafe (cadastre)'],
        'opening_hours' => { added: [], removed: [{ 'day' => 1 }], changed: [{ 'day' => 3, 'opens_at' => ['10:00', '10:30'] }] } }
    end

    def expect_forged_as_withdrawn
      place.forge!
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
      expect([day(1), day(2).opens_at, day(3).opens_at]).to eq([nil, '09:00', '10:30'])
    end

    it 'shows what the forge would change after withdraw_source, on the members it keeps and on their members, and the members it removes' do
      place.withdraw_source(business_directory)
      diff = place.forge_diff
      expect(diff['tenants']).to eq(added: [], removed: [{ 'id' => books.id }], changed: [cafe_withdrawn])
      expect_forged_as_withdrawn
    end

    it 'shows what the forge would change after withdraw_members, on the member and on its members' do
      place.withdraw_members(:tenants, cafe, business_directory)
      expect(place.forge_diff['tenants']).to eq(added: [], removed: [], changed: [cafe_withdrawn])
      expect_forged_as_withdrawn
    end

    it 'leaves every entry as it was, so a forge after it gives what the forge alone gives' do
      place.withdraw_source(business_directory)
      entries = -> { [loaded(cafe), *loaded(cafe).opening_hours].flat_map { |record| record.data_entries.map { |entry| [entry.id, entry.value, entry.marked_for_destruction?] } } }
      place.tenants.each { |tenant| tenant.opening_hours.load }
      before = entries.()
      place.forge_diff
      place.forge_diff(through_setters: true)
      expect(entries.()).to eq(before)
      expect_forged_as_withdrawn
    end

    it 'shows the same with through_setters: true' do
      place.expire_data_entries(business_directory)
      expect(changed(place.forge_diff(through_setters: true), cafe)).to include('name' => ['Corner Café', 'Corner Cafe (cadastre)'])
    end

    it 'changes nothing, so a forge after it gives what the forge alone gives' do
      place.expire_members(:tenants, cafe, business_directory)
      place.forge_diff
      place.forge!
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
    end

    it 'shows the members expire_members reaches, and no other' do
      place.expire_members(:tenants, cafe, business_directory)
      expect(place.forge_diff['tenants'][:changed].map { |member| member['id'] }).to eq([cafe.id])
    end

    it 'shows the changes when the expired member list was the only one, as the forge forges the loaded members' do
      LaForge::DataEntry.where(record: place, source_id: cadastre.id).delete_all
      place.reload.expire_data_entries(business_directory)
      expect(place.forge_diff['tenants']).to match(added: [], removed: [], changed: [a_hash_including('id' => cafe.id, 'name' => ['Corner Café', 'Corner Cafe (cadastre)'])])
    end

    it "diffs no member when nothing is pending, so it reads none of the members' entries" do
      place.tenants.load
      statements = sql_statements { expect(place.forge_diff['tenants']).to eq(added: [], removed: [], changed: []) }
      expect(statements.grep(/`record_type` = 'Tenant'/)).to be_empty
    end

    context 'with a complete list from the other source' do
      let(:cadastre_mode) { :complete }

      it 'shows the member it keeps changing, and the member it leaves out as removed' do
        place.withdraw_source(business_directory)
        expect(place.forge_diff['tenants']).to eq(added: [], removed: [{ 'id' => books.id }], changed: [cafe_withdrawn])
        expect_forged_as_withdrawn
      end
    end
  end

  describe 'withdraw_members' do
    include_context 'with tenants'

    it 'keeps a member another source lists, falling back on its attributes, and leaves the other members alone' do
      place.forge! { place.withdraw_members(:tenants, [cafe], business_directory) }
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
      expect(directory_entries(cafe)).to be_empty
      expect([day(1), day(2).opens_at, day(3).opens_at]).to eq([nil, '09:00', '10:30'])
      expect(books.reload.unit).to eq('2B')
      expect(place.member_sources(:tenants, id: books.id)[:listed_by]).to eq([business_directory])
    end

    it 'removes a member no other source lists' do
      place.forge! { place.withdraw_members(:tenants, [books], business_directory) }
      expect(Tenant.exists?(books.id)).to be(false)
      expect(Tenant.exists?(cafe.id)).to be(true)
    end

    it 'gives the same result for a member given by its key hash, cast as a member list casts it, with the association not loaded' do
      expect(place.tenants).not_to be_loaded
      place.forge! { place.withdraw_members(:tenants, [{ id: cafe.id.to_s }], business_directory) }
      expect(directory_entries(cafe)).to be_empty
    end

    it 'raises for a member it cannot name, as a member list does' do
      expect { place.withdraw_members(:tenants, [Tenant.new], business_directory) }.to raise_error(LaForge::InvalidValue, /unsaved/)
      expect { place.withdraw_members(:tenants, [place], business_directory) }.to raise_error(LaForge::InvalidValue, /Place/)
    end

    it 'raises for a key hash without the key, naming the call and what to pass' do
      expect { place.withdraw_members(:tenants, [{ external_id: 'cafe' }], business_directory) }
        .to raise_error(ArgumentError, /withdraw_members names each tenant of Place#tenants by id, which \{"external_id" => "cafe"\} does not give. Pass the Tenant record, its key as \{id: \.\.\.\}/)
    end

    it "raises for a member that is not the owner's and that the source's member list does not cover, naming it" do
      expect { place.withdraw_members(:tenants, [{ id: 999_999 }], business_directory) }
        .to raise_error(ArgumentError, /withdraw_members names id 999999 in Place#tenants, but the place has no such member and business_directory's member list does not cover it/)
    end

    it 'withdraws a member whose inclusion and entries from the source had already expired' do
      place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, business_directory, mode: :edit, expires_at: Time.current)
      place.forge! { [cafe, books].each { |tenant| loaded(tenant).laforge.expire_data_entries(business_directory) } }
      place.reload
      expect(Tenant.exists?(books.id)).to be(true)

      place.forge! { place.withdraw_members(:tenants, [cafe, books], business_directory) }
      expect(Tenant.exists?(books.id)).to be(false)
      expect(directory_entries(cafe)).to be_empty
    end

    it "forgets the source's tombstone of a member it excluded" do
      kiosk = place.tenants.create!(name: 'Kiosk')
      place.record_data_entries({ tenants: [{ id: kiosk.id }] }, cadastre, mode: :edit)
      place.forge!
      place.record_data_entries({ tenants: { exclude: [{ id: kiosk.id }] } }, business_directory, mode: :edit)
      place.forge!
      tombstone = place.reload.data_entries.tombstones(:tenants).sole

      place.forge! { place.withdraw_members(:tenants, [tombstone], business_directory) }
      expect(place.reload.data_entries.tombstones(:tenants)).to be_empty
    end

    it "raises for a source's complete list, naming the mode to record it with" do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, business_directory) }
      expect { place.withdraw_members(:tenants, [cafe], business_directory) }.to raise_error(ArgumentError, /business_directory has a complete list.*mode: :partial/)
    end

    it 'raises for a member list that has expired as a whole' do
      place.forge! { place.expire_data_entries(business_directory, attributes: :tenants) }
      expect { place.reload.withdraw_members(:tenants, [cafe], business_directory) }.to raise_error(ArgumentError, /has expired as a whole.*withdraw_source/)
    end

    it 'raises for a has_one' do
      expect { place.withdraw_members(:marker, [{}], business_directory) }.to raise_error(ArgumentError, /has_one.*withdraw_source/)
    end

    it 'looks up the source only to name it when it raises' do
      place.tenants.load
      expect(sql_statements { place.withdraw_members(:tenants, [cafe], business_directory) }.grep(/laforge_data_sources/)).to be_empty
    end
  end

  describe 'expire_members' do
    include_context 'with tenants'

    it "stops the source counting for the member and falls back, keeping the member, its values and the source's entries readable" do
      expect(place.tenants).not_to be_loaded
      place.forge! { place.expire_members(:tenants, [cafe, books], business_directory) }
      place.reload
      expect(Tenant.where(id: [cafe.id, books.id]).count).to eq(2)
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
      expect(directory_entries(cafe)).to all(be_expired)
      expect(LaForge::DataEntry.where(record: cafe.opening_hours, source_id: business_directory.id)).to all(be_expired)
      expect(place.member_sources(:tenants, id: cafe.id)[:listed_by]).to eq([cadastre])
      expect(place.member_coverage(:tenants, business_directory, id: cafe.id)).to eq(:expired)
      expect(place.source_values(:tenants)[business_directory].map { |member| member['id'] }).to contain_exactly(cafe.id, books.id)
    end

    it 'returns nil' do
      expect(place.expire_members(:tenants, cafe, business_directory)).to be_nil
    end

    it 'leaves the source covering its other members' do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      expect(place.reload.member_coverage(:tenants, business_directory, id: books.id)).to eq(:include)
      expect(directory_entries(books)).to all(have_attributes(expires_at: nil))
    end

    it 'counts again once the source lists the member again' do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      travel_to(1.minute.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: [{ id: cafe.id, name: 'Corner Café', unit: '1A' }] }, business_directory, mode: :edit) }
      end
      expect(cafe.reload).to have_attributes(name: 'Corner Café', unit: '1A')
      expect(place.reload.member_coverage(:tenants, business_directory, id: cafe.id)).to eq(:include)
    end

    it "raises for a source's complete list, naming the mode to record it with" do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, business_directory) }
      expect { place.expire_members(:tenants, [cafe], business_directory) }.to raise_error(ArgumentError, /complete list.*mode: :partial/)
    end

    it 'raises for a has_one' do
      expect { place.expire_members(:marker, [{}], business_directory) }.to raise_error(ArgumentError, /has_one.*expire_data_entries/)
    end

    it "raises for a member that is not the owner's, rather than expiring nothing" do
      expect { place.expire_members(:tenants, [{ id: 999_999 }], business_directory) }.to raise_error(ArgumentError, /expire_members names id 999999/)
    end
  end

  describe "removing a member's entries before its owner's forge" do
    include_context 'with tenants'

    it 'has the owner\'s forge forge the member, as an entry marked for destruction stopped counting' do
      loaded(cafe).remove_data_entries(attribute_names: :name, sources: business_directory)
      place.forge!
      expect(cafe.reload.name).to eq('Corner Cafe (cadastre)')
    end
  end

  describe 'member_coverage' do
    let(:cafe) { place.tenants.create!(name: 'Corner Café') }
    let(:books) { place.tenants.create!(name: 'Harbor Books') }

    it 'says how a partial list covers a member' do
      place.forge! { place.record_data_entries({ tenants: { include: [{ id: cafe.id }], exclude: [{ id: books.id }] } }, business_directory, mode: :partial) }
      expect(place.member_coverage(:tenants, business_directory, id: cafe.id)).to eq(:include)
      expect(place.member_coverage(:tenants, cadastre, id: cafe.id)).to be_nil
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }] }, business_directory, mode: :edit, expires_at: Time.current) }
      expect(place.member_coverage(:tenants, business_directory, id: cafe.id)).to eq(:expired)
    end

    it 'casts the key as a member list does, and raises for a key hash without the key' do
      place.forge! { place.record_data_entries({ tenants: { include: [{ id: cafe.id }] } }, business_directory, mode: :partial) }
      expect(place.member_coverage(:tenants, business_directory, id: cafe.id.to_s)).to eq(:include)
      expect { place.member_coverage(:tenants, business_directory, name: 'Corner Café') }.to raise_error(ArgumentError, /member_coverage names each tenant/)
    end

    it 'says that a complete list excludes every member it does not include' do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }] }, cadastre) }
      expect(place.member_coverage(:tenants, cadastre, id: books.id)).to eq(:exclude)
    end
  end
end
