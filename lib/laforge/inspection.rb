module LaForge
  # `Inspection` is used to find where a laforged record's values and tracked associations' members came from
  module Inspection
    extend ActiveSupport::Concern

    API = %i[data_source? data_source_keys source_values member_sources member_coverage unlisted_members new_member tombstones membership_expiries].freeze
    CLASS_API = %i[source_values].freeze

    # Whether the source has entries on this record
    def data_source?(source)
      filter_data_entries_in_memory(sources: source).any?
    end

    # Returns the keys of the sources with entries on this record, for `attributes` when given
    def data_source_keys(attributes: nil)
      filter_data_entries_in_memory(attributes: attributes).map(&:source).map(&:key).uniq
    end

    # Returns what each source says about the members of the tracked association `name`, as
    # { source => [member hashes] } (see the class method)
    def source_values(name)
      self.class.source_values(name, records: [record])[record.id] || {}
    end

    # Returns { membership: source, listed_by: [sources], excluded_by: [sources], attributes: { attribute => source } }
    # for one member
    def member_sources(name, **member)
      reset_resolver_unless_held # selects the ruleset and reads the rules again, unless an enclosing forge holds them
      TrackedAssociation.new(record, self.class.association(name)).member_sources(member.stringify_keys)
    end

    # Returns how the source's member list for the tracked association `name` covers one member, given by its key:
    # :include, :exclude, :expired when that inclusion or exclusion, or the whole member list, has expired, or nil when
    # it doesn't cover the member or the source has no member list. A complete list excludes every member it doesn't
    # include.
    def member_coverage(name, source, **member)
      TrackedAssociation.new(record, self.class.association(name)).coverage(member.stringify_keys, DataSource.normalize_source_id(source))
    end

    # Returns the saved members of the tracked association `name` that no member list a forge reads includes, such as
    # rows no member list has named, and members only an expired member list or an inactive source's member list
    # included. A forge leaves them as they are, so an importer can decide what to do with them. Deletes nothing.
    def unlisted_members(name)
      TrackedAssociation.new(record, self.class.association(name)).unlisted_members
    end

    # Returns the member a forge of this record built for the new member that `token` identifies in the tracked
    # association `name`, which is the one recorded with `'new' => token` (see AssociationConfig), or nil when no forge
    # has built it. The member is unsaved until the record is saved, and the same instance has its id after. A record
    # that is reloaded returns nil, as its member lists name the member by its id by then.
    def new_member(name, token)
      TrackedAssociation.new(record, self.class.association(name)).built_member(token)
    end

    # Returns the tombstones of the tracked association `name` (see Tombstone)
    def tombstones(name)
      TrackedAssociation.new(record, self.class.association(name)).tombstones
    end

    # Returns the expiries in the member lists of the tracked association `name` (see MemberList). The `expiring` scope
    # (see Expiring) finds only rows, so it misses these.
    def membership_expiries(name)
      TrackedAssociation.new(record, self.class.association(name)).membership_expiries
    end

    class_methods do
      # Returns what each source says about the members of the tracked association `name` on each of `records`, as
      # { record_id => { source => [member hashes] } }
      def source_values(name, records:)
        TrackedAssociation.source_values(model, association(name), records)
      end
    end
  end
end
