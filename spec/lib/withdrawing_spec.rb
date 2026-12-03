require 'spec_helper'

# The business directory stops providing a place, or some of its tenants. The cadastre, a lower precedence source,
# provides some of the same values.
describe 'Withdrawing a source' do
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
end
