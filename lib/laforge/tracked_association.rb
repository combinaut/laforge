module LaForge
  # `TrackedAssociation` is used to record, forge and inspect one owner's has_many or has_one association declared with
  # `laforged associations:`, described by an `AssociationConfig`, which also defines how members are named by key. The
  # class methods act on the association across owners.
  #
  # Each source's entry for the association on the owner is its member list (see MemberList). Membership is
  # whether a member belongs to the association, decided per member by the highest-precedence member list that covers
  # it. A row no member list names is left alone.
  #
  # A forge of the owner applies membership. A member it removes goes when the owner is saved, per the association's
  # `dependent:` option. What a member list says about a member besides its key waits there as pending until a forge
  # includes the member, and is then recorded on the member as the source's entries, like attributes recorded on the
  # member directly. So nothing is created for a member membership excludes, and a member's attributes are resolved on
  # the member alone. The owner's forge forges the members it records on or withdraws a source from, and each loaded
  # member with a loaded entry that newly counts as expired, its own or one on a loaded member below it. That includes
  # an expiry on a source that fired while recording on the member directly, and then the forge applies that recording's
  # other values too. Any other member is forged on its own.
  #
  # Withdrawing a source from a member drops the source's entries on the member, and makes each of its member lists for
  # the member's own tracked associations withdraw every member it named. A forge withdraws each source whose member
  # list excludes or withdrew a member the forge keeps.
  #
  # An instance reads the owner's member lists and members when it first needs them, so each operation uses a new one.
  class TrackedAssociation
    class << self
      # Makes the member model laforged if it is not, and autosaves the association so the owner's save writes what a
      # forge changes on its members. Its members are then validated with the owner, as `accepts_nested_attributes_for`
      # has them validated, which a has_one declared without `autosave: true` would otherwise skip.
      def declare(owner_class, config)
        # Loads the member's class now, unlike Rails' own macros, so the member model is laforged and usable on its own
        # as soon as its owner is loaded. LaForge's part of loading it reads no database.
        config.klass.laforged unless config.klass.respond_to?(:laforge)
        return if config.reflection.options[:autosave] == true # Rails already added the validations

        config.reflection.autosave = true
        owner_class.send(:define_autosave_validation_callbacks, config.reflection)
      end

      # Returns { owner id => { source => [member hashes] } } for `records`, each member hash as
      # `with_member_attributes` builds it. A source gives the members its member list includes, then the other rows it
      # has entries on. An owner no source has anything on is left out.
      def source_values(owner_class, config, records)
        owner_keys = records.to_h { |record| [record.id, config.owner_key(record)] } # members point at the owner key, entries at the id
        entries = DataEntry.where(record_type: owner_class.base_class.name, record_id: owner_keys.keys, attribute_name: config.name).preload(:source).group_by(&:record_id)
        rows = member_rows(owner_class, config, owner_keys.values.compact)
        member_entries = DataEntry.where(record_type: config.klass.base_class.name, record_id: rows.map(&:id)).preload(:source).to_a
                                  .reject { |entry| config.nested_config(entry.attribute_name) }
                                  .group_by(&:record_id)
        rows_by_owner = rows.group_by { |record| record[config.owner_foreign_key] }

        owner_keys.each_with_object({}) do |(owner_id, owner_key), result|
          member_lists = (entries[owner_id] || []).to_h { |entry| [entry.source, MemberList.new(entry.value)] }
          values = values_by_source(config, member_lists, rows_by_owner[owner_key] || [], member_entries)
          result[owner_id] = values if values.any?
        end
      end

      # @api private
      # Whether `record`, or a loaded member below it, has a loaded entry that newly counts as expired: one with an
      # unsaved expiry that has passed. Reads only what is loaded, so it makes no query.
      def newly_expired_entry?(record)
        entries = record.association(:data_entries)
        return true if entries.loaded? && entries.target.any? { |entry| entry.will_save_change_to_expires_at? && entry.expired? }

        record.class.laforge.associations.each_value.any? do |config|
          association = record.association(config.name.to_sym)
          association.loaded? && Array.wrap(association.target).any? { |member| newly_expired_entry?(member) }
        end
      end

      # See `LaForge.resolved_tombstone`.
      def resolved_tombstone(record, source)
        raise ArgumentError, "#{record.class.name} #{record.id} already exists; resolved_tombstone checks a new member before it is created" if record.persisted?

        source_id = DataSource.normalize_source_id(source)
        tracked_associations_of(record).each do |tracked|
          found = tracked.resolved_tombstone(record, source_id)
          return found if found
        end
        nil
      end

      # @api private
      # Runs the block, which destroys `record`, then has the member lists of each owner that tracks `record` as a member
      # stop naming it (see `#forget_destroyed`), so a forge doesn't build it again, as it would for a member named by key
      # columns. The owners are found before the destroy, through the record's belongs_to associations (see
      # `tracked_associations`), and so is whether each association's scope holds the record, with one query for each
      # association that has a scope. Left alone are an association whose scope leaves the record out, and one a forge
      # removed the record from, whose member lists the forge settled (see `Record#removed_by_forge`).
      def forgetting_destroyed(record)
        forgotten = tracked_associations(record).select { |tracked| tracked.holds?(record) }
        yield
        forgotten.each { |tracked| tracked.forget_destroyed(record) } if record.destroyed?
      end

      private

      # Returns the members of the owners with `owner_keys` (see `AssociationConfig#owner_key`), in the association's
      # scope unless the scope takes the owner, which cannot be applied to several owners at once
      def member_rows(owner_class, config, owner_keys)
        scope = config.klass.where(config.owner_foreign_key => owner_keys)
        scope = scope.where(config.owner_type_column => owner_class.polymorphic_name) if config.owner_type_column
        reflection_scope = config.reflection.scope
        scope = scope.merge(config.klass.unscoped.instance_exec(&reflection_scope)) if reflection_scope&.arity&.zero?
        scope.to_a
      end

      # Returns { source => [member hashes] } for one owner, given its `member_lists` by source, its member `rows`, and
      # `member_entries` by member id
      def values_by_source(config, member_lists, rows, member_entries)
        rows = rows.reject { |record| config.blank_key?(config.record_key(record)) }.index_by { |record| config.record_key(record) }
        sources = (member_lists.keys + rows.values.flat_map { |record| (member_entries[record.id] || []).map(&:source) }).uniq

        sources.to_h do |source|
          listed = listed_members(config, member_lists[source], rows, member_entries, source)
          [source, listed + members_with_entries_only(config, listed, rows, member_entries, source)]
        end
      end

      # Returns the member hash of each member `list` includes, or none when the source has no member list
      def listed_members(config, list, rows, member_entries, source)
        (list&.include || []).map do |member|
          pending = list.pending.select { |item| config.key_of(item['key']) == config.key_of(member) }.sort_by { |item| item['recorded_at'] }
          with_member_attributes(config, member, rows[config.key_of(member)], member_entries, source, pending)
        end
      end

      # Returns the member hash of each of `rows` that `listed` leaves out and the source has entries on
      def members_with_entries_only(config, listed, rows, member_entries, source)
        rows.values.reject { |record| listed.any? { |member| config.key_of(member) == config.record_key(record) } }
            .select { |record| (member_entries[record.id] || []).any? { |entry| entry.source == source } }
            .map { |record| with_member_attributes(config, config.key_hash(record), record, member_entries, source, []) }
      end

      # Returns the member's hash as `source` gives it, merging in order:
      # - its key, or nothing for a new member or a tombstone
      # - the source's entries on the member
      # - the source's pending items for it, each without the attributes the member has a newer entry for from the
      #   source
      def with_member_attributes(config, member, record, member_entries, source, pending)
        entries = record ? (member_entries[record.id] || []).select { |entry| entry.source == source } : []
        member = config.build_attributes(member)
        values = entries.to_h { |entry| [entry.attribute_name, entry.value] }
        pending.each do |item|
          recorded_at = Time.iso8601(item['recorded_at'])
          newer = entries.select { |entry| entry.recorded_at && entry.recorded_at > recorded_at }.map(&:attribute_name)
          values.merge!(RecordingSettings.strip(item['attributes']).except(*newer))
        end
        member.merge(values)
      end

      # Returns a TrackedAssociation for each tracked association the record belongs to through one of its belongs_to
      # associations. Raises when there is none, naming what it checked.
      def tracked_associations_of(record)
        found = tracked_associations(record)
        return found if found.any?

        checked = record.class.reflect_on_all_associations(:belongs_to).map do |reflection|
          owner = record.public_send(reflection.name)
          owner ? "#{owner.class.name} #{owner.id} through #{reflection.name}" : "#{reflection.name}, which is not set"
        end
        raise ArgumentError, "#{record.class.name} is not a member of an association LaForge tracks (checked #{checked.join('; ').presence || 'no belongs_to associations'}). " \
                             "Set its owner first, and declare the association with `laforged associations:` on the owner"
      end

      # Returns a TrackedAssociation for each tracked association the record belongs to through one of its belongs_to
      # associations, leaving out an owner being destroyed, whose member lists go with it (see
      # `LaForge::ActiveRecord.destroying?`). An owner is loaded only when its model, or a model inheriting from it,
      # tracks the record's model on that foreign key.
      def tracked_associations(record)
        record.class.reflect_on_all_associations(:belongs_to).flat_map do |reflection|
          next [] unless tracked_by_owner_model?(record, reflection)

          owner = record.public_send(reflection.name)
          next [] if owner.nil? || !owner.class.respond_to?(:laforge) || LaForge::ActiveRecord.destroying?(owner.class, owner.id)

          owner.class.laforge.associations.values.select { |config| tracks?(config, record, reflection) }.map { |config| new(owner, config) }
        end
      end

      # Whether the model the belongs_to `reflection` of `record` names, or a model inheriting from it, tracks the record's
      # model on the reflection's foreign key. Reads no database.
      def tracked_by_owner_model?(record, reflection)
        owner_class = reflection.polymorphic? ? record[reflection.foreign_type]&.safe_constantize : reflection.klass
        return false unless owner_class

        [owner_class, *owner_class.descendants].any? do |model|
          model.respond_to?(:laforge) && model.laforge.associations.each_value.any? { |config| tracks?(config, record, reflection) }
        end
      end

      def tracks?(config, record, reflection)
        record.is_a?(config.klass) && config.pointed_at_by?(reflection)
      end
    end

    attr_reader :owner, :config

    def initialize(owner, config)
      @owner = owner
      @config = config
    end

    # Applies a source's edits to its member list with `edit_member`, one member at a time, and leaves the rest of the
    # member list as it is. `value` is what `AssociationConfig#edits` takes. The settings' precedence is set for the
    # source on the association, with their expiry, even when there is nothing to edit. Each member edited takes the
    # settings, or its wrapper's. A has_one's edit is its single member, recorded as a complete list, so it raises for
    # exclusions given as { exclude: [...] } unless the member model has an `exclude` attribute. `recorded_at`, when
    # given, is when the edit was made, and its precedence rule is made at that time rather than now (see Expiring).
    def edit(value, source, settings: RecordingSettings::DEFAULT, recorded_at: nil)
      at = recorded_at || Time.current
      unless config.collection?
        if value.is_a?(Hash) && value.stringify_keys.key?('exclude') && !config.klass.attribute_names.include?('exclude')
          raise ArgumentError, "#{owner.class.name}##{config.name} is a has_one, whose edit is its single member, so it has no exclusions. Record nil to remove its member"
        end

        return record(value, source, settings: settings, recorded_at: at)
      end

      config.edits(value).each { |action, member, tombstone| edit_member(member, source, action, recorded_at: at, settings: settings, tombstone: tombstone) }
      return unless settings.precedence_given?

      rule = owner.laforge.write_precedence_rule(config.name, source, settings, made_at: recorded_at)
      owner.laforge.note_replayed(config.name, recorded_at, [rule]) if recorded_at
    end

    # Writes the source's member list of `members`, replacing its previous one. `members` is a list of members, or for
    # `partial: true` either a list to include or { include: [...], exclude: [...] }, with `tombstone: false` for
    # exclusions that keep nothing once they remove their member. `settings` are the member list's. Their precedence is
    # set for the source on the association, with their expiry, and both are given to every attribute the member list's
    # pending items record. The member list's entry takes their `expires_at` alone (see
    # `RecordingSettings#for_member_list`). A wrapped member or exclusion takes its wrapper's settings instead, and an
    # `expires_at` of its own other than the member list's is kept among the member list's expiries (see MemberList). It
    # replaces the previous member list as `MemberList::Complete.replacing` and `MemberList::Partial.replacing` do, once
    # the previous one has forgotten the source's own tombstones of the new members included (see
    # `forgetting_own_tombstones`). Raises for a partial list of a has_one, for members AssociationConfig rejects, and
    # as `assert_removable_without_tombstone!` does.
    def record(members, source, settings: RecordingSettings::DEFAULT, partial: false, recorded_at: Time.current)
      raise ArgumentError, "#{owner.class.name}##{config.name} is a has_one, which takes a complete list. Record it without mode: :partial" if partial && !config.collection?

      included, excluded, tombstone = partial ? partial_members(members, settings) : [normalize_with_settings(members, settings), [], true]
      assert_removable_without_tombstone!(excluded.map(&:first), source) unless tombstone
      keys = included.map(&:first)
      config.assert_references_exist!(owner, keys)
      assert_placeholder_keys_unused!(keys, source)
      pending = included.map { |key_hash, attributes, member_settings| MemberList.pending_item(key_hash, attributes, recorded_at, settings: member_settings) }
      expiries = member_expiries(included + excluded, settings)

      previous = forgetting_own_tombstones(member_list(source), source, included)
      value =
        if partial then MemberList::Partial.replacing(previous, config, include: keys, exclude: excluded.map(&:first), pending: pending, expiries: expiries, tombstone: tombstone)
        else MemberList::Complete.replacing(previous, config, include: keys, pending: pending, expiries: expiries)
        end
      owner.laforge.write_data_entry(config.name, value, source, settings: settings.for_member_list, recorded_at: recorded_at)
    end

    # Changes the source's member list for one member. A source with no member list, or an expired one, gets a partial
    # one. `action` is one of:
    # - :include: includes the member, and adds what the edit says about it as a pending item after the earlier ones, so
    #   each edit changes only the attributes it names. Its nested lists are edits too. A new member that is one of the
    #   source's own tombstones has that tombstone forgotten first (see `forgetting_own_tombstones`).
    # - :exclude: leaves the member out of a complete list, or adds it to a partial list's exclusions. With
    #   `tombstone: false`, the exclusion keeps nothing once a forge has removed the member (see MemberList).
    # - :forget: drops the member from a partial list, and the member list's tombstone when the member is one. Raises
    #   for a complete list, which covers every member.
    # Excluding or forgetting a member drops its pending items, and may withdraw it (see
    # `MemberList::Complete#excluding` and `MemberList::Partial#forgetting`). The member's inclusion or exclusion takes
    # the settings' `expires_at` as its own, in place of any an earlier edit gave it, and forgetting the member drops
    # its expiry. The member list's entry keeps its own expiry, unless it has expired, when the new member list has
    # none. Raises for an `expires_at:` on an exclusion from a complete list, which cannot expire, for a wrapper on a
    # member to forget, as `assert_editable!` and `assert_removable_without_tombstone!` do, and as
    # `AssociationConfig#assert_references_exist!` and `AssociationConfig#assert_excludable!` do. `tombstone` applies to
    # an exclusion alone.
    def edit_member(member, source, action, recorded_at: Time.current, settings: RecordingSettings::DEFAULT, tombstone: true)
      raise ArgumentError, "#{owner.class.name}##{config.name}: forgetting a member takes no settings; remove LaForge.with_settings around it" if action == :forget && RecordingSettings.wrapped?(member)

      tombstone = true unless action == :exclude
      (member, attributes, member_settings), = normalize_with_settings([member], settings, attributes: action == :include, edit: true)
      config.assert_references_exist!(owner, [member]) if action == :include
      assert_placeholder_keys_unused!([member], source) if action == :include
      config.assert_excludable!(owner, [member]) if action == :exclude && tombstone
      previous = member_list(source)
      previous = forgetting_own_tombstones(previous, source, [[member, attributes]]) if action == :include
      assert_editable!(previous, member, action, member_settings, tombstone)
      assert_removable_without_tombstone!([member], source) unless tombstone

      expiry = MemberList.expiry_item(config.key_hash(member), member_settings.expires_at) if member_settings.expires_at
      value =
        case action
        when :include then previous.including(config, member, MemberList.pending_item(member, attributes, recorded_at, edit: true, settings: member_settings), expiry: expiry)
        when :exclude then tombstone ? previous.excluding(config, member, expiry: expiry) : previous.excluding(config, member, expiry: expiry, tombstone: false)
        when :forget then previous.forgetting(config, member)
        end
      owner.laforge.write_data_entry(config.name, value, source, settings: edit_entry_settings(source, settings), recorded_at: recorded_at)
    end

    # Expires at `at` the source's inclusion or exclusion of each of `members`, and its entries on each (see
    # `Recording#expire_members`)
    def expire_members(members, source_id, at)
      assert_collection!(source_id)
      entry = counting_entry(source_id)
      assert_partial!(entry, source_id) if entry
      keys = config.normalize_members(members, attributes: false).map(&:first)
      value = entry && MemberList.new(entry.value).expiring(config, keys, at)
      entry.value = value if value
      expire_source_from(keys, source_id, at)
    end

    # Expires at `at` the source's entries on each member named in `keys`, a list of key hashes, and on that member's own
    # members, down every level
    def expire_source_from(keys, source_id, at)
      members_named(keys, source_id).each { |member| member.laforge.expire_source_entries(source_id, nil, at) }
    end

    # Returns the expiries in every one of the owner's member lists for the association, as
    # [{ source_id:, key:, expires_at: }]. Expired items are included, and so are the member
    # lists of inactive sources, expired member lists and member lists marked for destruction. An item with no
    # `expires_at`, stored with an expiry on a source before membership expired only at a time, never expires, so it is
    # left out.
    def membership_expiries
      owner.laforge.filter_data_entries_in_memory(attributes: config.name).flat_map do |entry|
        MemberList.new(entry.value).expiries.select { |item| item['expires_at'] }.map do |item|
          { source_id: entry.source_id, key: item['key'], expires_at: Time.iso8601(item['expires_at']) }
        end
      end
    end

    # Whether the association holds `record`, which is about to be destroyed: a forge has not removed it, its stored
    # foreign key points at the owner, compared as the foreign key's column casts it, and the association's scope, when
    # it has one, finds it, with one query
    def holds?(record)
      return false if record.laforge.removed_by_forge.include?(config)
      return false if record.attribute_in_database(config.owner_foreign_key) != record.class.type_for_attribute(config.owner_foreign_key).cast(config.owner_key(owner))

      config.reflection.scope.nil? || association.scope.exists?(record.id)
    end

    # Has every member list of the association on the owner stop naming `record`, a destroyed member
    # (see `MemberList#forgetting_destroyed`), in the member lists of inactive sources and expired ones too. Then a
    # member keyed by primary key that a partial list still excludes gets a tombstone, as when a forge removes it (see
    # `entomb`), so a source listing it again is still recognized. Reads only the association's entries. Each changed
    # entry is saved now, keeping its recorded_at, since its source said nothing new. One with unsaved changes of its
    # own is changed in memory, for the owner's save to write too. When the destroy is rolled back, the owner's loaded
    # entries get their values back. For a member keyed by primary key, the owner's precedence orders for the member
    # follow its exclusion, as `entomb_member` and `forgotten_member_rules` have them, and are saved or destroyed now
    # likewise, and the owner's loaded orders get their keys back when the destroy is rolled back. Reads only the
    # association's orders for single members, unless the owner's rules are loaded. A member keyed by its columns keeps
    # them, as its key still names the same member.
    def forget_destroyed(record)
      entries = stored_member_lists
      values = entries.to_h { |entry| [entry, entry.value] }
      saved = entries.reject { |entry| entry.new_record? || entry.changed? }
      rules = config.primary_keyed? ? (@member_rules = stored_member_rules) : []
      states = rules.to_h { |rule| [rule, [rule.member_key, rule.marked_for_destruction?]] }
      saved_rules = rules.reject { |rule| rule.new_record? || rule.changed? || rule.marked_for_destruction? }
      key = config.record_key(record)
      entries.each do |entry|
        value = MemberList.new(entry.value).forgetting_destroyed(config, key)
        entry.value = value unless value == entry.value
      end
      entomb_member(record, entries, entries.select(&:counts_for_forging?)) if config.tombstone_matcher
      forgotten_member_rules([key], entries).each(&:mark_for_destruction) if config.primary_keyed?
      restore_rules_on_rollback(states.reject { |rule, state| state == [rule.member_key, rule.marked_for_destruction?] }, saved_rules)
      saved.select(&:changed?).each(&:save!)
      saved_rules.each { |rule| rule.marked_for_destruction? ? owner.precedence_rules.destroy(rule) : (rule.save! if rule.changed?) }
      restore_on_rollback(values, saved) if owner.association(:data_entries).loaded?
    end

    # Applies membership to the owner's members in memory, for the owner's save to write. It also forges each loaded
    # member with an entry that newly counts as expired (see `newly_expired_entry?`), whoever expired it, so a member
    # `expire_data_entries` reached falls back at its owner's forge. When no member list counts, as when every one has
    # expired, the forge applies no membership. In that case it only drops the members earlier forges built and the
    # owner has not saved, and forges those loaded members.
    def forge
      if member_lists.empty?
        discard_created if created.any?
        config.members_of(owner).select { |member| TrackedAssociation.newly_expired_entry?(member) }.each(&:forge) if association.loaded?
        return
      end

      include_removed_members
      recognize_tombstones(save: true)
      discard_created
      records = included_records + undecided.map { |key| existing.delete(key) } # one an earlier forge removed stays in the owner's pending writes
      forge_members(records)
      write_order(records) # after the members' forges, so list order replaces a position recorded on a member
      clear_pending
      forget_removed_without_tombstone
      prune_withdrawn
      entomb if config.tombstone_matcher
      forget_rules_of_removed if config.primary_keyed?
      remove_unclaimed(records)
    end

    # Returns what a forge would do to the members, without changing anything, or nil when no source has a member
    # list for the association:
    # - added: each member it would build, as its key, or as what the sources say about it for a new member
    # - removed: the key of each member it would remove
    # - changed: the key of each member whose pending items would change it, merged with those changes
    # - skipped: present only when it has members, the key of each one it would not build, because it is named by an id
    #   that is not one of the owner's, or because no source described it and it is named by a tombstone's key or is
    #   invalid with its key alone
    def diff
      return if member_lists.empty?

      recognize_tombstones(save: false)
      changed = changed_members
      added, skipped = included.reject { |member| existing.key?(config.key_of(member)) }.partition { |member| buildable?(member) }

      {
        added: added.map { |member| added_member(member) },
        removed: (existing.keys - included_keys - undecided).map { |key| config.key.zip(key).to_h },
        changed: changed
      }.tap { |result| result[:skipped] = skipped.map { |member| config.key_hash(member) } if skipped.any? }
    end

    # Names each saved member of `created` by its id, in place of its placeholder key, in every member list of the
    # association, expired or not, since `source_values` and `withdraw_source` read what an expired one names. A member
    # built by its key columns keeps that key. Each changed member list is saved at once and keeps its recorded_at, since
    # its source said nothing new. So is each of the owner's precedence orders for a member built for a tombstone's key.
    def name_created(created)
      names = created.select { |_, record| record.persisted? }.transform_values { |record| config.key_hash(record) }
      return if names.empty?

      owner.laforge.filter_data_entries_in_memory(attributes: config.name).each do |entry|
        next if entry.destroyed? || entry.marked_for_destruction?

        value = MemberList.new(entry.value).renamed(config, names)
        entry.update!(value: value) unless value == entry.value
      end
      rename_member_rules(names).each { |rule| rule.save! if rule.persisted? }
    end

    # Returns the tombstone that would decide the membership of the unsaved member `record` against the source with
    # `source_id` listing it, as `LaForge.resolved_tombstone` does. That is the first one the tombstone matcher matches
    # to it whose source outranks that source, or nil, which it also is when the association has no tombstone matcher.
    def resolved_tombstone(record, source_id)
      return unless config.tombstone_matcher

      outranking = held_tombstones.select { |tombstone| owner.laforge.outranks?(config.name, tombstone.source_id, source_id, member_key: config.rule_key(config.key_of(tombstone.key))) }
      match_tombstone(record, outranking.uniq(&:token)) # each holder ranked, as an order for the member can rank any first
    end

    # Returns the tombstones whose exclusions have not expired in the member lists a forge reads, which leaves out those
    # of inactive sources, expired entries and entries marked for destruction. The highest-precedence source's come
    # first, and each token once.
    def tombstones
      held_tombstones.uniq(&:token)
    end

    # Returns `list` with each new member the tombstone matcher matches to a tombstone named by that tombstone's key,
    # as the next forge names it (see `recognize_tombstones`)
    def recognized(list)
      names = recognized_names(list)
      names.empty? ? list : MemberList.new(list.renamed(config, names))
    end

    # Returns the member a forge built for the new member named by the placeholder key with `token`, or nil when none
    # has. It is the unsaved one in the owner's pending writes, or the one the owner's save created, unless a member
    # list names a new member by the placeholder key again since. A new member a forge named by a tombstone's key is the
    # member built for that key. Raises unless members are keyed by primary key.
    def built_member(token)
      unless config.primary_keyed?
        reason = config.key.any? ? "members are keyed by #{config.key.join(', ')}" : 'has a single member with no key'
        raise ArgumentError, "#{owner.class.name}##{config.name} #{reason}, so no new member has a token. Find the member in #{owner.class.name}##{config.name} by its key"
      end

      key = [AssociationConfig::NEW_MEMBER, token]
      built = owner.laforge.pending_writes.new_members.dig(config.name, token)
      return built if built

      listed_again = owner.laforge.filter_data_entries_in_memory(attributes: config.name).any? { |entry| MemberList.new(entry.value).includes?(config, key) }
      owner.laforge.saved_new_members.dig(config.name, token) unless listed_again
    end

    # Returns an unsaved member pointing at the owner, with the association scope's attributes and the member model's
    # columns among `attributes`, except its primary key.
    def unsaved_member(attributes)
      new_member(member_columns(RecordingSettings.strip(attributes)))
    end

    def member_sources(member)
      key = config.key_of(member)
      record = config.members_of(owner).find { |candidate| config.record_key(candidate) == key }
      candidates = record ? record.laforge.forging_entries.reject { |entry| entry.marked_for_destruction? || config.nested_config(entry.attribute_name) } : []
      record&.laforge&.reset_resolver_unless_held # a loaded member's selector value may have changed since it last ranked

      lists = lists_for(key)
      deciding = lists.find { |_, list| list.decision(config, key) } if named_keys.include?(key) # as `resolution` counts a decision

      decision = deciding && deciding[1].decision(config, key)

      {
        membership: (deciding[0].source if decision == :include),
        decided_by: deciding&.first&.source,
        decision: decision,
        listed_by: lists.select { |_, list| list.decision(config, key) == :include }.map { |entry, _| entry.source },
        excluded_by: lists.select { |_, list| list.partial? && list.decision(config, key) == :exclude }.map { |entry, _| entry.source },
        attributes: record ? record.laforge.resolve_entries(candidates).transform_values { |deciding, _| deciding.source } : {}
      }
    end

    # Returns the owner's saved members that no member list a forge reads includes (see `Inspection#unlisted_members`).
    # Reads the loaded member lists and loads the association, so it makes no query per member.
    def unlisted_members
      config.members_of(owner).select(&:persisted?).reject do |member|
        key = config.record_key(member)
        member_lists.any? { |_, list| list.decision(config, key) == :include }
      end
    end

    private

    # Returns [included, excluded, tombstone] for a partial list's `members`, a list to include or
    # { include: [...], exclude: [...], tombstone: false }, the members as `normalize_with_settings` returns them and
    # `tombstone` as `AssociationConfig#tombstone_option` does. Raises for other keys in the hash, and for an exclusion
    # with a tombstone that `AssociationConfig#assert_excludable!` rejects.
    def partial_members(members, settings)
      lists = members.is_a?(Hash) ? members.stringify_keys : { 'include' => members }
      unknown = lists.keys - %w[include exclude tombstone]
      if unknown.any?
        raise ArgumentError, "#{owner.class.name}##{config.name}: a partial list is given as a list of members or as { include:, exclude:, tombstone: }, not with #{unknown.join(', ')}. " \
                             'To forget a member, record it with mode: :edit'
      end

      tombstone = config.tombstone_option(lists)
      included = normalize_with_settings(lists['include'] || [], settings)
      excluded = normalize_with_settings(lists['exclude'] || [], settings, attributes: false)
      config.assert_excludable!(owner, excluded.map(&:first)) if tombstone
      [included, excluded, tombstone]
    end

    # Returns [[key hash, attributes, settings], ...] for `members`, normalized as `AssociationConfig#normalize_members`
    # does, each with its wrapper's settings or `settings`. Raises for a wrapper around the whole list, and as
    # `AssociationConfig#assert_no_match_below!` and `assert_member_precedence!` do.
    def normalize_with_settings(members, settings, attributes: true, edit: false)
      if RecordingSettings.wrapped?(members)
        raise ArgumentError, "#{owner.class.name}##{config.name}: LaForge.with_settings can wrap each member, or the association's whole value, not a list of members"
      end

      given = members.is_a?(Array) ? members.map { |member| settings.for(member) } : nil
      normalized = config.normalize_members(given ? given.map(&:first) : members, attributes: attributes, edit: edit)
      normalized.zip(given ? given.map(&:last) : Array.new(normalized.size, settings)).map do |(key_hash, member_attributes), member_settings|
        config.assert_no_match_below!(member_attributes, member_settings)
        assert_member_precedence!(key_hash, member_attributes, member_settings, settings)
        [key_hash, member_attributes, member_settings]
      end
    end

    # Raises for a member with no attributes wrapped with a precedence other than the one `settings` give, since a
    # precedence ranks the source for the whole association
    def assert_member_precedence!(key_hash, attributes, member_settings, settings)
      return unless member_settings.precedence_given? && attributes.empty? && !(settings.precedence_given? && settings.precedence == member_settings.precedence)

      raise ArgumentError, "#{owner.class.name}##{config.name}: LaForge.with_settings(precedence:) around #{config.describe_key(config.key_of(key_hash))}, which has no attributes, " \
                           "would rank the source for the whole association. Pass the precedence for the call, or wrap the association's whole value"
    end

    # Returns an expiries item (see MemberList) for each of `members`, as `normalize_with_settings` returns them, whose
    # settings give an expiry other than the member list's `settings`
    def member_expiries(members, settings)
      members.filter_map do |key_hash, _, member_settings|
        MemberList.expiry_item(key_hash, member_settings.expires_at) if member_settings.expires_at && member_settings.expires_at != settings.expires_at
      end
    end

    # Raises when one of `members`, key hashes the source's member list is to include, is a new member whose placeholder
    # key another source's member list includes, naming that source. The two sources' new members would otherwise be
    # one member. An expired member list counts too, since a forge names its members the same way as everywhere else
    # (see `name_created`). Member lists marked for destruction are left out, as are the nested member lists a forge
    # records from pending items, which were recorded before the forge could check them.
    def assert_placeholder_keys_unused!(members, source)
      placeholders = members.select { |member| config.new_member?(member) }.map { |member| config.key_of(member) }
      return if placeholders.empty? || owner.laforge.replaying?

      source_id = DataSource.normalize_source_id(source)
      owner.laforge.filter_data_entries_in_memory(attributes: config.name).each do |entry|
        next if entry.source_id == source_id || entry.marked_for_destruction?

        list = MemberList.new(entry.value)
        used = placeholders.find { |key| list.includes?(config, key) }
        next unless used

        listing = entry.expired? ? "#{entry.source.key}'s expired member list" : "#{entry.source.key}'s member list"
        raise ArgumentError, "#{owner.class.name}##{config.name}: the #{config.describe_key(used)} already names a new member in #{listing}. " \
                             "Pass another token for this new member, or name the one #{entry.source.key} listed by its #{config.klass.primary_key} " \
                             "once #{owner.class.name} #{owner.id.inspect} is saved"
      end
    end

    # Returns `previous`, the source's member list, having forgotten each of its tombstones that the tombstone matcher
    # matches to a new member among `included`, given as [[key hash, attributes], ...]. The source excluded the member
    # and now includes it, and the later of the two counts, so the tombstone goes as a `forget:` edit drops it, and a
    # forge builds the member as a new one. Other sources' tombstones are left for the forge to match (see
    # `recognize_tombstones`), which decides the member by precedence. Tombstones whose exclusion has expired are left
    # too.
    def forgetting_own_tombstones(previous, source, included)
      return previous unless config.tombstone_matcher && previous.tombstones.any?

      source_id = DataSource.normalize_source_id(source)
      included.inject(previous) do |list, (member, attributes)|
        next list unless config.new_member?(member)

        own = list.counting_tombstones(config).map { |item| Tombstone.new(owner, config, source_id, item) }
        found = match_tombstone(unsaved_member(attributes), own)
        found ? MemberList.new(list.forgetting(config, found.key)) : list
      end
    end

    # Raises when the source's `previous` member list cannot take the edit `action` of `member`, with `member_settings`
    # and `tombstone`:
    # - forgetting a member of a complete list, which covers every member
    # - excluding a member from a complete list with `tombstone: false`, since a complete list goes on excluding every
    #   member it leaves out
    # - excluding a member from a complete list with `expires_at:`, since that exclusion cannot expire
    def assert_editable!(previous, member, action, member_settings, tombstone)
      return if previous.partial?

      described = config.describe_key(config.key_of(member))
      if action == :forget
        raise ArgumentError, "#{owner.class.name}##{config.name}: the source has a complete list, which covers every member, so forgetting #{described} " \
                             'would exclude it rather than leave it to other sources. Record the member list with mode: :partial first, or exclude the member'
      end
      unless tombstone
        raise ArgumentError, "#{owner.class.name}##{config.name}: the source has a complete list, which goes on excluding #{described} once it leaves it out, " \
                             'so even with tombstone: false the forge would not add it back when a lower precedence source lists it. Record the member list with mode: :partial first, or leave out tombstone: false'
      end
      return unless action == :exclude && member_settings.expires_at

      raise ArgumentError, "#{owner.class.name}##{config.name}: the source has a complete list, which excludes #{described} by leaving it out, " \
                           'and leaving a member out cannot expire. Record the member list with mode: :partial, or exclude the member from another source'
    end

    def assert_collection!(source_id)
      return if config.collection?

      source = DataSource.find(source_id).key
      raise ArgumentError, "#{owner.class.name}##{config.name} is a has_one, whose member list is complete. To expire what #{source} provides for it, " \
                           "call expire_data_entries('#{source}', attributes: [:#{config.name}]) on the #{owner.class.model_name.human.downcase}"
    end

    # Raises for a complete list, which covers every member until the source records another
    def assert_partial!(entry, source_id)
      return if MemberList.new(entry.value).partial?

      source = DataSource.find(source_id).key
      raise ArgumentError, "#{owner.class.name}##{config.name}: #{source} has a complete list, which covers every member, so an expired inclusion would exclude the member rather than leave it to other sources. " \
                           "Record #{source}'s complete list again without the members it no longer provides, or record its member list with mode: :partial"
    end

    def counting_entry(source_id)
      entry = source_entry(source_id)
      entry unless entry.nil? || entry.marked_for_destruction? || entry.expired?
    end

    # Returns the members named in `keys`, a list of key hashes, loading the association, with the source's entries on them
    # preloaded. For a new member, the member is the one a forge built for it and the owner has not saved yet. Every row
    # with a named key counts, so when several rows share a key, which a forge raises for, each is returned. A tombstone's
    # key names no member.
    def members_named(keys, source_id)
      by_key = config.members_of(owner).group_by { |record| config.record_key(record) }
      members = keys.flat_map { |member| config.key_of(member).then { |key| by_key[key] || [created[key]].compact } }
      preload_for_expiry(members, source_id)
      members
    end

    # Raises when another source's member list includes one of `members`, key hashes the source is to exclude with
    # `tombstone: false`, naming that source. That member list would still name the member once a forge removed it,
    # so the next forge would add it back, or it would name a row that is gone. Every other source's member list counts,
    # inactive sources' too, except those that have expired or are marked for destruction, and an inclusion that has
    # expired.
    def assert_removable_without_tombstone!(members, source)
      source_id = DataSource.normalize_source_id(source)
      owner.laforge.association_member_lists(config, inactive: true).each do |entry, list|
        next if entry.source_id == source_id || entry.marked_for_destruction? || entry.expired?

        found = members.map { |member| config.key_of(member) }.find { |key| list.includes?(config, key) && !list.expired?(config, key) }
        next unless found

        raise ArgumentError, "Cannot exclude #{config.klass.name} #{config.describe_key(found)} from #{owner.class.name} #{owner.id.inspect}'s #{config.name} with tombstone: false, " \
                             "since #{entry.source.key}'s member list includes it, and would still name it once a forge removed it. " \
                             "Leave out tombstone: false for an exclusion that stops lower precedence sources from adding it back, or exclude it this way once #{entry.source.key}'s member list no longer includes it"
      end
    end

    # Adds the members an earlier forge removed in the owner's pending writes to `existing`, so this forge can include
    # them again
    def include_removed_members
      owner.laforge.pending_writes.removed_members(config).each { |record| existing[config.record_key(record)] ||= record }
    end

    # Names each new member whose pending item the tombstone matcher matches to a tombstone by that tombstone's key in
    # the member lists, so membership decides it as the excluded member it was. With `save: true` the entries take the
    # renamed member lists too, to be saved with the owner, and the owner's pending writes keep which placeholder key
    # became which tombstone's key. Leaves the member lists as they are when the association has no tombstone matcher or
    # no tombstones.
    def recognize_tombstones(save:)
      return unless config.tombstone_matcher

      known = tombstones
      return if known.empty?

      @named_keys = nil # the renamed lists name other keys
      @member_lists = member_lists.map do |entry, list|
        next [entry, list] if entry.marked_for_destruction?

        names = tombstone_names(list, known)
        next [entry, list] if names.empty?

        value = list.renamed(config, names)
        entry.value = value if save
        owner.laforge.pending_writes.recognized_members(config).merge!(names.transform_values { |tombstone| config.key_of(tombstone) }) if save
        [entry, MemberList.new(value)]
      end
    end

    # Returns what `recognized` renames in `list`, as `tombstone_names` does, from the tombstones that count
    def recognized_names(list)
      known = config.tombstone_matcher ? tombstones : []
      known.empty? ? {} : tombstone_names(list, known)
    end

    # Returns { placeholder key => tombstone key hash } for each new member of `list` whose pending item the tombstone
    # matcher matches to one of `known`
    def tombstone_names(list, known)
      list.pending.each_with_object({}) do |item, result|
        next unless config.new_member?(item['key'])

        found = match_tombstone(unsaved_member(item['attributes']), known)
        result[config.key_of(item['key'])] = found.key if found
      end
    end

    # Returns the one of `tombstones` the tombstone matcher picks for `member`, or nil. Raises when the matcher returns
    # a record it was not given.
    def match_tombstone(member, tombstones)
      return if tombstones.empty?

      records = tombstones.map(&:record)
      found = config.tombstone_matcher.call(member, records)
      return if found.nil?

      index = records.index { |record| record.equal?(found) }
      raise ArgumentError, "#{owner.class.name}##{config.name} tombstone_matcher: returned #{found.inspect}, which is not one of the tombstones it was given; return one of them, or nil" unless index

      tombstones[index]
    end

    # Drops from `created` the members an earlier forge built, not saved yet, that membership does not include, and
    # takes each out of the association, so the owner's save does not create it
    def discard_created
      (created.keys - included_keys).each do |key|
        record = created.delete(key)
        if config.collection?
          association.target.delete(record)
        elsif association.target.equal?(record)
          association.target = nil
        end
      end
    end

    # Returns a record for each member membership includes, in order, and records each one's pending items on it. An
    # existing member is taken out of `existing`, and its removal by an earlier forge is canceled (see `keep`). A member
    # that does not exist is the one an earlier forge built, or is built now, and is left out when it is skipped.
    def included_records
      included.filter_map do |member|
        key = config.key_of(member)
        items = pending.fetch(key, [])
        record = existing.delete(key)&.then { |kept| keep(kept, key) } || created[key] || add(member, described: items.any?)
        next unless record

        recorded_on << record if record.laforge.replay_pending(items).any?
        record
      end
    end

    # Cancels an earlier forge's removal of `record`, the member with `key`. When that forge took out a member a forge
    # built (see `remove_unclaimed`), it goes back in the association and in `created`, so a later forge drops it again
    # when membership no longer includes it.
    def keep(record, key)
      canceled = owner.laforge.pending_writes.cancel_removal(config, record)
      return record unless canceled && record.new_record?

      created[key] = record
      association.target << record if config.collection? && association.target.none? { |member| member.equal?(record) }
      record
    end

    # Returns a member built for an included `member` that does not exist, or nil when it is skipped. Each member built
    # is kept in `created` by its key, so a later forge before the save finds it, or drops it when membership no longer
    # includes it. A member named by an id that is not one of the owner's is skipped with a warning, since LaForge does
    # not create a record with a given id. A member named by a tombstone's key is skipped when `described` is false,
    # since the key alone says nothing about the member. A member list can go on naming the key after the tombstone's
    # exclusion stops counting. It is built when a source next lists it with its attributes. Any other is built by
    # `build`, which can skip it too.
    def add(member, described:)
      return if config.tombstone?(member) && !described

      if config.primary_keyed? && !config.unsaved?(member)
        owner.logger&.warn("LaForge skipped #{config.klass.name} #{config.key_of(member).first.inspect} in #{owner.class.name} #{owner.id}'s #{config.name}: " \
                           "membership includes it, but it is no longer one of them. List it without its #{config.klass.primary_key} to create a new one")
        return
      end

      record = build(member, described: described)
      created[config.key_of(member)] = record if record
      record
    end

    # Returns a new member with the association scope's attributes and `AssociationConfig#build_attributes`, or nil
    # after logging a warning when `described` is false and the member is invalid with those alone. A collection member
    # is built in the association. A has_one member is built outside it, because Rails replaces a has_one's current
    # member as soon as one is built through it, and the forge has the owner's save remove the current one.
    def build(member, described:)
      attributes = config.build_attributes(member)
      record = config.collection? ? association.build(attributes) : new_member(attributes)
      return record if described || record.valid?

      association.target.delete(record) if config.collection?
      owner.logger&.warn("LaForge skipped the #{config.klass.name} with #{config.describe_key(config.key_of(member))} in #{owner.class.name} #{owner.id}'s #{config.name}: " \
                         "membership includes it, but it does not exist and is invalid with its key alone (#{record.errors.full_messages.to_sentence}). " \
                         'It is created when a source next lists it with its attributes')
      nil
    end

    # Writes each record's position in `records` to the association's order column, when it has one
    def write_order(records)
      return unless config.order_column

      records.each_with_index { |record, index| record[config.order_column] = config.order_descending ? records.size - 1 - index : index }
    end

    # Forges each member the forge recorded pending items on or withdrew a source from, and each of `records` with an
    # entry that newly counts as expired (see `newly_expired_entry?`)
    def forge_members(records)
      newly_expired = records.select { |record| TrackedAssociation.newly_expired_entry?(record) }
      (recorded_on + withdraw_from_members(records) + newly_expired).uniq.each(&:forge)
    end

    # Withdraws each source whose member list excludes or withdrew a member from that member, for each saved one of
    # `records`. Returns the members a withdrawn source had entries on, which need forging.
    def withdraw_from_members(records)
      records.select do |record|
        next false if record.new_record?

        key = config.record_key(record)
        withdrawing = member_lists.select { |_, list| list.decision(config, key) == :exclude || list.withdrew?(config, key) }
        withdrawing.map { |entry, _| record.laforge.withdraw(entry.source_id, owner) }.any?
      end
    end

    # Drops from the member lists the pending items of the included members, which the forge has recorded on them. A
    # member list whose inclusion of the member has expired keeps them, as the forge did not record them. Each member
    # list keeps its recorded_at, since its source said nothing new.
    def clear_pending
      member_lists.each do |entry, list|
        remaining = list.pending.reject { |item| included_keys.include?(config.key_of(item['key'])) && !list.expired?(config, config.key_of(item['key'])) }
        next if remaining.size == list.pending.size

        entry.value = list.with(pending: remaining)
      end
    end

    # Forgets, in each member list, each member it excludes with `tombstone: false` that the forge leaves out of the
    # association, so the member list keeps neither the exclusion nor a tombstone for it (see
    # `MemberList::Partial#forgetting`). Each member list keeps its recorded_at, since its source said nothing new.
    def forget_removed_without_tombstone
      kept = included_keys + undecided
      member_lists.each do |entry, _|
        next if entry.marked_for_destruction?

        list = MemberList.new(entry.value)
        removed = list.no_tombstone.reject { |member| kept.include?(config.key_of(member)) }
        entry.value = removed.inject(entry.value) { |value, member| MemberList.new(value).forgetting(config, member) } if removed.any?
      end
    end

    # Empties each member list's withdrawn list, which the forge has applied. A partial list left with no members and no
    # pending items is marked for destruction, to go with the owner's save, whether or not it withdrew any.
    def prune_withdrawn
      member_lists.each do |entry, _|
        next if entry.marked_for_destruction?

        list = MemberList.new(entry.value)
        if list.vacant?
          entry.mark_for_destruction
        elsif list.withdrawn.any?
          entry.value = list.with(withdrawn: [])
        end
      end
    end

    # Gives a tombstone to each member left in `existing`, which the forge removes, that a partial list excludes by an
    # exclusion that has not expired. Every member list, expired or not, names the member by the tombstone's key in place
    # of its id. That includes inactive sources' member lists, so they still name it when the source is active
    # again. Each excluding member list keeps the tombstone.
    #
    # The member lists name the member by the tombstone's key rather than keep its id, because a new row can take a
    # removed row's id, as when MySQL before 8.0 restarts and sets AUTO_INCREMENT to the highest id plus one, and the
    # exclusion would then remove that row. The key also tells an excluded member from a row that went some other way.
    def entomb
      entries = owner.laforge.association_member_lists(config, inactive: true).map(&:first).reject(&:marked_for_destruction?)
      existing.each_value { |record| entomb_member(record, entries, member_lists.map(&:first)) }
    end

    # Gives `record` a tombstone when a partial list among `counting` excludes it by an exclusion that has not expired.
    # Each of `entries` then names it by the tombstone's key, and each excluding list keeps the tombstone (see `entomb`).
    def entomb_member(record, entries, counting)
      key = config.record_key(record)
      excluding = counting.reject(&:marked_for_destruction?).select { |entry| MemberList.new(entry.value).then { |list| list.partial? && list.decision(config, key) == :exclude } }
      return if excluding.empty?

      tombstone = { AssociationConfig::TOMBSTONE => SecureRandom.hex(8) }
      item = MemberList.tombstone_item(tombstone, tombstone_attributes(record), Time.current)
      entries.each do |entry|
        list = MemberList.new(MemberList.new(entry.value).renamed(config, { key => tombstone }))
        tombstones = excluding.any? { |excluder| excluder.equal?(entry) } ? list.tombstones + [item] : list.tombstones
        value = list.with(tombstones: tombstones)
        entry.value = value unless value == entry.value
      end
      rename_member_rules({ key => tombstone }) # so the exclusion keeps the rank the owner gave the member
    end

    # Has the owner's save destroy the orders `forgotten_member_rules` finds for each member the forge removes, unless a
    # later forge before the save keeps the member (see `PendingWrites#forget_rules`)
    def forget_rules_of_removed
      return if existing.empty? || member_rules.empty?

      entries = owner.laforge.association_member_lists(config, inactive: true).map(&:first)
      forgotten = forgotten_member_rules(existing.keys, entries).group_by(&:member_key)
      existing.each { |key, record| owner.laforge.pending_writes.forget_rules(record, forgotten.fetch(config.rule_key(key), [])) }
    end

    # Returns the owner's precedence orders, not marked for destruction, for each member in `keys` that none of
    # `entries`, the association's member lists, names any more, as when the member is gone and no exclusion of it stays.
    # An order for a member named by its id would otherwise rank a new row that took the id.
    def forgotten_member_rules(keys, entries)
      named = entries.reject(&:marked_for_destruction?).flat_map { |entry| MemberList.new(entry.value).listed_keys(config) }.map { |member| config.key_of(member) }
      forgotten = (keys - named).map { |key| config.rule_key(key) }
      forgotten.empty? ? [] : member_rules.select { |rule| forgotten.include?(rule.member_key) && !rule.marked_for_destruction? }
    end

    # Names the owner's precedence orders for each member whose key is in `names` by the key hash `names` maps it to, in
    # memory, and returns the orders renamed
    def rename_member_rules(names)
      stored = names.to_h { |key, key_hash| [config.rule_key(key), config.rule_key(config.key_of(key_hash))] }
      member_rules.select { |rule| stored.key?(rule.member_key) }.each { |rule| rule.member_key = stored[rule.member_key] }
    end

    # Gives each order for a single member in `states`, which `forget_destroyed` renamed or marked for destruction, the
    # member key and mark it had, `[member_key, marked]`, when the current transaction rolls back, as
    # `restore_on_rollback` does for the member lists. Each of `saved` is left with no unsaved change, and one destroyed
    # is put back among the owner's loaded rules.
    def restore_rules_on_rollback(states, saved)
      return if states.empty? || !owner.association(:precedence_rules).loaded? # the owner holds none of them

      ::ActiveRecord::Base.current_transaction.after_rollback do
        loaded = owner.precedence_rules.target
        states.each do |rule, (key, marked)|
          was_saved = saved.any? { |candidate| candidate.equal?(rule) }
          rule.restore_attributes if was_saved # such as the updated_at of the rolled back save
          rule.member_key = key
          rule.clear_attribute_changes(['member_key']) if was_saved
          LaForge::ActiveRecord.set_marked_for_destruction(rule, marked)
          loaded << rule unless loaded.any? { |candidate| candidate.equal?(rule) }
        end
      end
    end

    # Returns the owner's precedence orders for single members of the association, or those `forget_destroyed` read
    def member_rules
      @member_rules || owner.laforge.member_precedence_rules.select { |rule| rule.attribute_name == config.name }
    end

    # Returns the owner's precedence orders for single members of the association, from the loaded rules when they are,
    # and otherwise read with one query for the association's alone
    def stored_member_rules
      return member_rules if owner.association(:precedence_rules).loaded?

      owner.precedence_rules.where(attribute_name: config.name).where.not(member_key: PrecedenceRule::ANY_MEMBER).to_a
    end

    # Returns the owner's member list entries for the association, without those marked for destruction, from the
    # loaded entries when they are, and otherwise read with one query for the association's alone
    def stored_member_lists
      return owner.data_entries.target.select { |entry| entry.attribute_name == config.name && !entry.marked_for_destruction? } if owner.association(:data_entries).loaded?

      owner.data_entries.where(attribute_name: config.name).to_a
    end

    # Gives each of the owner's loaded entries the value it had in `values` when the current transaction rolls back, and
    # leaves each of `saved`, which `forget_destroyed` saved, with no unsaved change
    def restore_on_rollback(values, saved)
      ::ActiveRecord::Base.current_transaction.after_rollback do
        values.each do |entry, value|
          entry.value = value
          entry.clear_attribute_changes(['value']) if saved.include?(entry)
        end
      end
    end

    # Returns the removed member's columns as JSON values, without its primary key, its timestamps and its link to the
    # owner
    def tombstone_attributes(record)
      member_columns(record.attributes).except('created_at', 'updated_at').transform_values(&:as_json)
    end

    # Removes each member left in `existing`, which the forge does not keep, per the association's `dependent:` option.
    # A collection member an earlier forge built, not saved yet, is taken out of the association, so the owner's save
    # does not insert it, and stays in the pending writes for a later forge to include again. A has_one's target becomes
    # the first of `records`.
    def remove_unclaimed(records)
      if config.collection?
        existing.each_value do |record|
          next owner.laforge.pending_writes.remove(config, record) unless record.new_record?

          association.target.delete(record)
          owner.laforge.pending_writes.remove_on_save(config, record)
        end
      else
        association.target = records.first
        existing.each_value { |record| owner.laforge.pending_writes.remove_on_save(config, record) }
      end
    end

    # Returns the key of each included member that exists and whose pending items would change it, merged with those
    # changes
    def changed_members
      included.filter_map do |member|
        record = existing[config.key_of(member)]
        items = pending.fetch(config.key_of(member), [])
        next unless record && items.any?

        changes = record.laforge.forge_diff_with(items)
        config.key_hash(record).merge(changes) if changes.any?
      end
    end

    # Whether a forge would build the included `member`, which does not exist
    def buildable?(member)
      return false if config.primary_keyed? && !config.unsaved?(member) # named by an id that is not one of the owner's
      return false if config.tombstone?(member) && !pending.key?(config.key_of(member)) # no source described it

      pending.key?(config.key_of(member)) || new_member(config.build_attributes(member)).valid?
    end

    # Returns the included `member`, which does not exist, as `diff` shows it added
    def added_member(member)
      return config.key_hash(member) unless config.unsaved?(member)

      pending.fetch(config.key_of(member), []).inject({}) { |attributes, (_, provided)| attributes.merge(RecordingSettings.strip(provided)) }
    end

    # Returns the member model's columns among `attributes`, without its primary key and its link to the owner
    def member_columns(attributes)
      attributes.slice(*config.klass.column_names).except(config.klass.primary_key, config.owner_foreign_key, config.owner_type_column)
    end

    # Returns a new member with the association scope's attributes and `attributes`, pointing at the owner but not in
    # the association
    def new_member(attributes)
      config.klass.new(association.scope.scope_for_create.merge(attributes)).tap do |member|
        member[config.owner_foreign_key] = config.owner_key(owner)
        member[config.owner_type_column] = owner.class.polymorphic_name if config.owner_type_column
      end
    end

    # Returns the members this forge recorded pending items on
    def recorded_on
      @recorded_on ||= []
    end

    def included_keys
      included.map { |member| config.key_of(member) }
    end

    # Returns the hashes of the members membership includes (see `resolution`)
    def included
      resolution.first
    end

    # Returns the keys of the existing members a forge leaves as they are (see `resolution`)
    def undecided
      resolution.last
    end

    # Returns [included, undecided], read from the member lists and `existing` when first called:
    # - included: the hashes of the members membership includes, the highest-precedence member list's first, without
    #   those whose referenced record does not exist
    # - undecided: the keys of the `existing` members a forge leaves as they are, which are those no member list names,
    #   and those no member list covers and none withdrew
    def resolution
      @resolution ||= begin
        decision = ->(key) { lists_for(key).lazy.filter_map { |_, list| list.decision(config, key) }.first }

        candidates = member_lists.flat_map { |_, list| list.include }.uniq { |member| config.key_of(member) }
        included = config.drop_dangling(candidates.select { |member| decision.(config.key_of(member)) == :include })
        included_keys = included.map { |member| config.key_of(member) }

        undecided = existing.keys.reject do |key|
          included_keys.include?(key) || (named_keys.include?(key) && (decision.(key) || member_lists.any? { |_, list| list.withdrew?(config, key) }))
        end

        [included, undecided]
      end
    end

    # Returns the member lists' pending items by member key, oldest first so they are recorded in the order the sources
    # provided them, as { key => [[source id, attributes, recorded_at, edit, settings], ...] }. The items of a member
    # whose inclusion in that member list has expired are left out.
    def pending
      @pending ||= begin
        items = member_lists.flat_map do |entry, list|
          RecordingSettings.without_deleted_sources(list.counting_pending(config)).map do |item|
            [config.key_of(item['key']), [entry.source_id, item['attributes'], Time.iso8601(item['recorded_at']), item['edit'] == true, RecordingSettings.from_item(item)]]
          end
        end
        items.sort_by { |_, (_, _, recorded_at)| recorded_at }.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      end
    end

    # Returns the owner's members by key (see `AssociationConfig#identified_members_of`). A forge takes out each member
    # it keeps, leaving those it removes.
    def existing
      @existing ||= config.identified_members_of(owner)
    end

    # Returns the members forges built and the owner has not saved yet, by key
    def created
      @created ||= owner.laforge.pending_writes.created_members(config)
    end

    # Returns the source's member list, or `MemberList.none` when it has none or its entry has expired. An expired
    # member list counts as if it did not exist, so one replacing it starts afresh and withdraws nothing. An entry
    # marked for destruction gives a member list that withdraws what it named, so a member list replacing it withdraws
    # those members.
    def member_list(source)
      entry = source_entry(source)
      entry && !entry.expired? ? MemberList.new(entry.value, marked: entry.marked_for_destruction?) : MemberList.none
    end

    # Returns `settings` for the source's entry an edit writes. They keep the entry's own expiry, unless it has
    # expired, when the edit starts a new member list with no expiry.
    def edit_entry_settings(source, settings)
      settings.with_entry_expiry(source_entry(source)&.expired? ? Expiring::NONE : nil)
    end

    def source_entry(source)
      owner.laforge.filter_data_entries_in_memory(attributes: config.name, sources: source).first
    end

    # Returns the association's entries in precedence order, each paired with its member list, as read when first called
    def member_lists
      @member_lists ||= owner.laforge.association_member_lists(config)
    end

    # Returns the keys of the members the member lists a forge reads name, as `AssociationConfig#key_of` returns them. A
    # complete list decides only the members some member list names.
    def named_keys
      @named_keys ||= member_lists.flat_map { |_, list| list.listed_keys(config) }.map { |member| config.key_of(member) }.to_set
    end

    # Returns every copy of the tombstones `tombstones` returns, one for each member list that holds it
    def held_tombstones
      member_lists.reject { |entry, _| entry.marked_for_destruction? }
                  .flat_map { |entry, list| list.counting_tombstones(config).map { |item| Tombstone.new(owner, config, entry.source_id, item) } }
    end

    # Returns `member_lists` in the order that decides the member with `key`. That is the order of the owner's rules for
    # that member when it has one that counts, then the order of `member_lists` among sources that rank alike, and
    # otherwise the order of `member_lists`.
    def lists_for(key)
      member_key = config.rule_key(key)
      @ranked_member_keys ||= member_rules.select(&:counts?).map(&:member_key).to_set
      return member_lists unless @ranked_member_keys.include?(member_key)

      member_lists.each_with_index.sort_by { |(entry, _), index| owner.laforge.rank_of(entry, member_key: member_key).map(&:-@) + [index] }.map(&:first)
    end

    def association
      owner.association(config.name.to_sym)
    end

    # Preloads the entries of the saved `members` and, for each of their tracked associations, its members and their
    # entries on the members the source has a member list for, so expiring issues no per-member query. An association
    # already loaded is left as it is, with its unsaved changes.
    def preload_for_expiry(members, source_id)
      saved = members.reject(&:new_record?)
      return if saved.empty?

      preload(saved, :data_entries)
      config.klass.laforge.associations.each_value do |nested|
        listing = saved.select { |member| member.data_entries.any? { |entry| entry.source_id == source_id && entry.attribute_name == nested.name } }
        preload(listing, nested.name.to_sym => :data_entries) if listing.any?
      end
    end

    def preload(records, associations)
      ::ActiveRecord::Associations::Preloader.new(records: records, associations: associations).call
    end
  end
end
