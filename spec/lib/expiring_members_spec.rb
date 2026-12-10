require 'spec_helper'

# The business directory stops providing some of a place's tenants. The cadastre, a lower precedence source, provides
# some of the same values, and the map editor outranks both.
describe 'Expiring members' do
  include ActiveSupport::Testing::TimeHelpers

  let!(:cadastre) { LaForge::DataSource.create!(key: 'cadastre', precedence: 21) }
  let!(:business_directory) { LaForge::DataSource.create!(key: 'business_directory', precedence: 22) }
  let!(:map_editor) { LaForge::DataSource.create!(key: 'map_editor', precedence: 23) }

  let(:place) { Place.create!(name: 'Harbor Building') }

  def directory_entries(record) = LaForge::DataEntry.where(record: record, source_id: business_directory.id)
  def directory_list = LaForge::DataEntry.find_by(record: place, attribute_name: 'tenants', source_id: business_directory.id)
  def listed_by(owner, name, **key) = owner.member_sources(name, **key)[:listed_by]
  def expiry_keys(owner, name, source) = owner.data_entries.membership_expiries(name).select { |item| item[:source_id] == source.id }.map { |item| item[:key] }

  # A place whose tenants and their opening hours the business directory lists, and whose cafe the cadastre lists too,
  # naming it and giving its Tuesday hours
  shared_context 'with tenants' do
    let!(:cafe) do
      place.record_data_entries({ tenants: [{ external_id: 'cafe', name: 'Corner Café', unit: '1A',
                                              opening_hours: [{ day: 1, opens_at: '08:00' }, { day: 2, opens_at: '09:00' }] },
                                            { external_id: 'books', name: 'Harbor Books', unit: '2B' }] }, business_directory, mode: :edit)
      place.forge!
      Tenant.find_by!(external_id: 'cafe')
    end
    let!(:books) { Tenant.find_by!(external_id: 'books') }

    before do
      place.record_data_entries({ tenants: [{ id: cafe.id, name: 'Corner Cafe (cadastre)', opening_hours: [{ day: 2, opens_at: '09:30' }] }] }, cadastre, mode: :edit)
      place.forge!
      place.reload
    end
  end

  describe 'expire_members' do
    include_context 'with tenants'

    it "stops the source counting for the member and falls back, keeping the member, its values and the source's entries readable" do
      expect(place.tenants).not_to be_loaded
      returned = :none
      place.forge! { returned = place.expire_members(:tenants, [cafe, books], business_directory) }
      expect(returned).to be_nil
      place.reload
      expect(Tenant.where(id: [cafe.id, books.id]).count).to eq(2)
      expect(cafe.reload).to have_attributes(name: 'Corner Cafe (cadastre)', unit: '1A')
      expect(cafe.opening_hours.find_by(day: 2).opens_at).to eq('09:30')
      expect(directory_entries(cafe)).to all(be_expired)
      expect(LaForge::DataEntry.where(record: cafe.opening_hours, source_id: business_directory.id)).to all(be_expired)
      expect(listed_by(place, :tenants, id: cafe.id)).to eq([cadastre])
      expect(expiry_keys(place, :tenants, business_directory)).to contain_exactly({ 'id' => cafe.id }, { 'id' => books.id })
      expect(place.source_values(:tenants)[business_directory].map { |member| member['id'] }).to contain_exactly(cafe.id, books.id)
    end

    it "leaves the other sources' entries on the member as they were" do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      expect(LaForge::DataEntry.where(record: cafe, source_id: cadastre.id)).to be_present.and all(have_attributes(expires_at: nil))
    end

    it 'leaves a member no other source lists as a row no member list includes, which member_sources shows' do
      expired = [cafe, books]
      place.forge! { place.expire_members(:tenants, expired, business_directory) }
      place.reload
      expect(expired.select { |tenant| listed_by(place, :tenants, id: tenant.id).empty? }).to eq([books])
      expect(place.unlisted_members(:tenants)).to eq([books])
    end

    it 'falls back at a forge of the owner before its save, and after the save only at a forge of the member' do
      place.expire_members(:tenants, [cafe], business_directory)
      place.save!
      place.reload.forge!
      expect(cafe.reload.name).to eq('Corner Café')
      cafe.forge!
      expect(cafe.reload.name).to eq('Corner Cafe (cadastre)')
    end

    it 'replaces an expiry the member has in the future with now' do
      place.record_data_entries({ tenants: [LaForge.with_settings({ id: books.id }, expires_at: 1.week.from_now)] }, business_directory, mode: :edit)
      place.forge!
      place.reload.forge! { place.expire_members(:tenants, [books], business_directory) }
      expect(place.reload.membership_expiries(:tenants).find { |item| item[:key] == { 'id' => books.id } && item[:source_id] == business_directory.id }[:expires_at]).to be <= Time.current
      expect(listed_by(place, :tenants, id: books.id)).to be_empty
    end

    it 'drops what the source holds pending for the member and has not forged' do
      place.record_data_entries({ tenants: [{ id: cafe.id, unit: '9Z' }] }, business_directory, mode: :edit)
      place.save!
      place.reload.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      expect(cafe.reload.unit).to eq('1A')
    end

    it "expires members of a has_many that points at the owner's `primary_key:` column" do
      stub_const('NumberedTenant', Class.new(ActiveRecord::Base))
      NumberedTenant.table_name = 'tenants'
      NumberedTenant.belongs_to :occupiable, polymorphic: true, primary_key: :number, optional: true
      stub_const('NumberedPlace', Class.new(ActiveRecord::Base))
      NumberedPlace.table_name = 'places'
      NumberedPlace.has_many :tenants, as: :occupiable, primary_key: :number, class_name: 'NumberedTenant'
      NumberedPlace.laforged(associations: { tenants: {} })
      owner = NumberedPlace.create!(name: 'Pier Building', number: 9_002)
      tenant = NumberedTenant.create!(name: 'Pier Café', occupiable: owner)
      tenant.record_data_entries({ unit: '3A' }, business_directory)
      tenant.save!
      owner.record_data_entries({ tenants: { include: [{ id: tenant.id }] } }, business_directory, mode: :partial)
      owner.save!
      owner = NumberedPlace.find(owner.id)
      owner.expire_members(:tenants, [tenant], business_directory)
      owner.save!
      expect(tenant.reload.occupiable_id).to eq(9_002)
      expect(directory_entries(tenant)).to be_present.and all(be_expired)
      expect(owner.reload.member_sources(:tenants, id: tenant.id)[:listed_by]).to be_empty
    end

    it 'loads the members and their entries with one query each per level, none per member' do
      statements = []
      counter = ->(*, payload) { statements << payload[:sql] unless payload[:name] == 'SCHEMA' || payload[:sql] =~ /\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { place.expire_members(:tenants, [cafe, books], business_directory) }
      expect(statements.size).to eq(5) # the owner's entries, the tenants and their entries, their opening hours and their entries
    end

    it 'leaves the source covering its other members' do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      expect(listed_by(place.reload, :tenants, id: books.id)).to eq([business_directory])
      expect(directory_entries(books)).to all(have_attributes(expires_at: nil))
    end

    it 'gives the same result for a member given by its key hash, cast as a member list casts it' do
      place.forge! { place.expire_members(:tenants, [{ id: cafe.id.to_s }], business_directory) }
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to eq([cadastre])
      expect(cafe.reload.name).to eq('Corner Cafe (cadastre)')
    end

    it 'expires a member keyed by its columns, cast as a member list casts it' do
      cafe.forge! { cafe.expire_members(:opening_hours, [{ day: '1' }], business_directory) }
      cafe.reload
      expect(expiry_keys(cafe, :opening_hours, business_directory)).to eq([{ 'day' => 1 }])
      expect(listed_by(cafe, :opening_hours, day: 1)).to be_empty
      expect(LaForge::DataEntry.where(record: cafe.opening_hours.find_by(day: 1), source_id: business_directory.id)).to all(be_expired)
      expect(cafe.opening_hours.find_by(day: 1).opens_at).to eq('08:00') # no other source provides it
    end

    it 'writes nothing until the save, and the save writes it without a forge, down every level' do
      place.expire_members(:tenants, [cafe], business_directory)
      expect(directory_entries(cafe)).to all(have_attributes(expires_at: nil))
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to contain_exactly(business_directory, cadastre)
      place.expire_members(:tenants, [cafe], business_directory)
      place.save!
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to eq([cadastre])
      expect(directory_entries(cafe)).to all(be_expired)
      expect(LaForge::DataEntry.where(record: cafe.opening_hours, source_id: business_directory.id)).to be_present.and all(be_expired)
    end

    it 'keeps the expiry a member already had, so expiring again changes nothing' do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      expiries = place.reload.membership_expiries(:tenants)
      travel_to(1.minute.from_now) { place.forge! { place.expire_members(:tenants, [cafe], business_directory) } }
      expect(place.reload.membership_expiries(:tenants)).to eq(expiries)
    end

    it 'counts again once the source lists the member again in an edit' do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      travel_to(1.minute.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: [{ id: cafe.id, name: 'Corner Café' }] }, business_directory, mode: :edit) }
      end
      expect(cafe.reload.name).to eq('Corner Café')
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to contain_exactly(business_directory, cadastre)
    end

    it 'counts again once the source records a partial list that includes the member' do
      place.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      travel_to(1.minute.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: { include: [{ id: cafe.id, name: 'Corner Café' }, { id: books.id }] } }, business_directory, mode: :partial) }
      end
      expect(cafe.reload.name).to eq('Corner Café')
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to contain_exactly(business_directory, cadastre)
    end

    it 'leaves a member whose inclusion expired to a later partial list without it, so a member only the source included stays as a row no member list names' do
      place.forge! { place.expire_members(:tenants, [cafe, books], business_directory) }
      travel_to(1.minute.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: { include: [] } }, business_directory, mode: :partial) }
      end
      expect(Tenant.exists?(books.id)).to be(true)
      expect(place.reload.unlisted_members(:tenants)).to eq([books])
    end

    it 'leaves out of the withdrawals of a later partial list a member whose inclusion an edit gave an expiry that has passed' do
      place.forge! { place.record_data_entries({ tenants: [{ id: books.id }] }, business_directory, mode: :edit, expires_at: 1.minute.from_now) }
      travel_to(2.minutes.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: { include: [{ id: cafe.id }] } }, business_directory, mode: :partial) }
      end
      expect(Tenant.exists?(books.id)).to be(true)
      expect(place.reload.unlisted_members(:tenants)).to eq([books])
    end

    it "keeps counting the source's entries on a member whose inclusion an edit gave an expiry that has passed, once a later partial list leaves it out" do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }] }, business_directory, mode: :edit, expires_at: 1.minute.from_now) }
      travel_to(2.minutes.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: { include: [{ id: books.id }] } }, business_directory, mode: :partial) }
        cafe.reload.forge!
      end
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to eq([cadastre])
      expect(cafe.reload.name).to eq('Corner Café') # the directory's, which still outranks the cadastre's
      expect(directory_entries(cafe)).to be_present.and(all(satisfy { |entry| !entry.expired? }))
    end

    it "gives the values an edit passes with a member its expiry, leaving the source's other entries on the member as they were" do
      expires_at = 1.minute.from_now
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id, unit: '1C' }] }, business_directory, mode: :edit, expires_at: expires_at) }
      entries = directory_entries(cafe).index_by(&:attribute_name)
      expect(entries['unit'].expires_at).to be_within(1.second).of(expires_at)
      expect(entries['name'].expires_at).to be_nil
      expect(place.reload.data_entries.membership_expiries(:tenants).find { |item| item[:source_id] == business_directory.id }[:expires_at]).to be_within(1.second).of(expires_at)
    end

    it "has the source's next complete list without a member remove it when an edit's expiry of its inclusion has passed" do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, business_directory) }
      place.forge! { place.reload.record_data_entries({ tenants: [{ id: books.id }] }, business_directory, mode: :edit, expires_at: 1.minute.from_now) }
      travel_to(2.minutes.from_now) do
        place.reload.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }] }, business_directory) }
      end
      expect(Tenant.exists?(books.id)).to be(false)
      expect(place.reload.unlisted_members(:tenants)).to be_empty
    end

    it "lets another source's exclusion decide the member once the source's inclusion has expired" do
      place.forge! { place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, cadastre, mode: :edit) } # the directory outranks it
      expect(Tenant.exists?(cafe.id)).to be(true)
      place.reload.forge! { place.expire_members(:tenants, [cafe], business_directory) }
      expect(Tenant.exists?(cafe.id)).to be(false)
    end

    it 'expires an exclusion, so a lower precedence source decides the member' do
      place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, business_directory, mode: :edit)
      place.save! # not forged, so the cafe is still there
      place.forge! { place.reload.expire_members(:tenants, [cafe], business_directory) }
      expect(Tenant.exists?(cafe.id)).to be(true)
      expect(place.reload.member_sources(:tenants, id: cafe.id)).to include(membership: cadastre, excluded_by: [])
    end

    it "expires the source's exclusion of a member named by a tombstone" do
      place.forge! { place.record_data_entries({ tenants: { exclude: [{ id: books.id }] } }, business_directory, mode: :edit) }
      tombstone = place.reload.tombstones(:tenants).sole
      place.forge! { place.expire_members(:tenants, [tombstone], business_directory) }
      expect(expiry_keys(place.reload, :tenants, business_directory)).to eq([{ 'tombstone' => tombstone.token }])
      expect(place.member_sources(:tenants, tombstone: tombstone.token)[:excluded_by]).to be_empty
    end

    it 'expires only the entries of a member the member list does not cover' do
      place.forge! { place.record_data_entries({ tenants: { forget: [{ id: cafe.id }] } }, business_directory, mode: :edit) }
      cafe.record_data_entries({ unit: '1A' }, business_directory)
      cafe.save!
      before = directory_list.value
      place.forge! { place.reload.expire_members(:tenants, [cafe], business_directory) }
      expect(directory_list.value).to eq(before)
      expect(directory_entries(cafe)).to be_present.and all(be_expired)
    end

    it 'expires only the entries of a source with no member list' do
      cafe.record_data_entries({ unit: '1C' }, map_editor)
      cafe.save!
      place.forge! { place.expire_members(:tenants, [cafe], map_editor) }
      expect(LaForge::DataEntry.find_by(record: place, attribute_name: 'tenants', source_id: map_editor.id)).to be_nil
      expect(LaForge::DataEntry.where(record: cafe, source_id: map_editor.id)).to all(be_expired)
      expect(cafe.reload.unit).to eq('1A')
    end

    it "expires only the members' entries when the source's partial list has expired as a whole" do
      directory_list.update!(expires_at: 1.minute.ago)
      before = directory_list.value
      place.forge! { place.reload.expire_members(:tenants, [books], business_directory) }
      expect(directory_list.value).to eq(before)
      expect(directory_entries(books)).to all(be_expired)
    end

    it 'expires an inactive source the same way' do
      business_directory.update!(active: false)
      place.forge! { place.reload.expire_members(:tenants, [cafe], business_directory) }
      business_directory.update!(active: true)
      expect(listed_by(place.reload, :tenants, id: cafe.id)).to eq([cadastre])
      expect(directory_entries(cafe)).to all(be_expired)
    end

    it 'raises for a key hash without the key, saying what to pass' do
      expect { place.expire_members(:tenants, [{ name: 'Corner Café' }], business_directory) }.to raise_error(ArgumentError, /named here by id, so a new member can't be named until it is saved. Pass the saved Tenant record, or its id/)
      expect { cafe.expire_members(:opening_hours, [{ opens_at: '08:00' }], business_directory) }.to raise_error(ArgumentError, /named here by key only \(day\), not opens_at/)
    end

    it "raises for a source's complete list, saying what to do instead" do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, business_directory) }
      expect { place.expire_members(:tenants, [cafe], business_directory) }
        .to raise_error(ArgumentError, /complete list.*Record business_directory's complete list again without the members it no longer provides, or record its member list with mode: :partial/)
    end

    it 'expires the entries of the members of a complete list that has expired, which no longer covers them' do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, business_directory) }
      directory_list.update!(expires_at: 1.minute.ago)
      place.forge! { place.reload.expire_members(:tenants, [books], business_directory) }
      expect(directory_entries(books)).to all(be_expired)
    end

    it 'raises for an unsaved record, saying to save it and pass the record or its id' do
      expect { place.expire_members(:tenants, [Tenant.new(name: 'Pier Café')], business_directory) }
        .to raise_error(LaForge::InvalidValue, 'Cannot name an unsaved Tenant in Place#tenants; save it first, then pass the record or its id')
    end

    it 'raises for an association the model does not track, naming those it does' do
      expect { place.expire_members(:tenantz, [], business_directory) }
        .to raise_error(LaForge::InvalidAttributeName, /Place#tenantz is not a tracked association. Pass one of .*tenants.*, or declare it with `laforged associations:`/)
    end

    it 'raises for a has_one, naming the call that expires it' do
      expect { place.expire_members(:marker, [{}], business_directory) }
        .to raise_error(ArgumentError, /has_one.*call expire_data_entries\('business_directory', attributes: \[:marker\]\) on the place/)
    end

    it "expires nothing for a member that is not the owner's, as expire_data_entries does, and still expires the others" do
      list_before = place.reload.data_entries.with_source(business_directory).with_attribute(:tenants).sole.value
      place.forge! { place.expire_members(:tenants, [{ id: 999_999 }], business_directory) }
      expect(place.reload.data_entries.with_source(business_directory).with_attribute(:tenants).sole.value).to eq(list_before)

      place.forge! { place.reload.expire_members(:tenants, [{ id: 999_999 }, books], business_directory) }
      expect(directory_entries(books)).to all(be_expired)
    end
  end
end
