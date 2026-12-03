module LaForge
  # `Recording` is used to record what sources say about a laforged record, as its data entries and its tracked
  # associations' member lists
  module Recording
    extend ActiveSupport::Concern

    API = %i[record_data_entry record_data_entries remove_data_entries withdraw_source withdraw_members expire_data_entries expire_members].freeze

    # RECORDED_COLUMNS are the columns of an entry that a recording makes the change again by changing (see Expiring)
    RECORDED_COLUMNS = ['value', *Expiring::COLUMNS].freeze

    # Default stands in for a forged entry when `return_to_defaults` assigns an attribute its default through
    # `Forging#assign_forged`, whose `WriterError` names the source of `entry`, the entry the call expired
    Default = Struct.new(:value, :entry) do
      def source = entry.source
    end

    # Record a single piece of information from a source.
    # Optionally pass `precedence` to set this record's precedence for the attribute and source, saved with the record.
    # Omitting it keeps an existing precedence, and passing nil removes it.
    # Pass a record or nil for a belongs_to association, which is recorded as its foreign key, and its type when
    # polymorphic.
    # A tracked association's value is a complete list, and the shapes a Rails form submits raise, as in the default
    # mode of `record_data_entries`.
    # `expires_at:`, `expires_on:` and `expires_when:` expire the entry, and a precedence passed with it, as for
    # `record_data_entries`. A value wrapped with `LaForge.with_settings` takes the wrapper's settings.
    # Raises for an attribute in an attribute group, whose attributes are recorded together with `record_data_entries`.
    def record_data_entry(attribute_name, value, source, precedence: NOT_GIVEN, expires_at: nil, expires_on: nil, expires_when: nil)
      self.class.assert_whole_groups!([attribute_name], where: "Recording #{record.class.name}##{attribute_name}")
      record_data_entries({ attribute_name => value }, source, precedence: precedence, expires_at: expires_at, expires_on: expires_on, expires_when: expires_when)
    end

    # Record several pieces of information from the same source.
    # `mode:` says what a tracked association's value does to the source's member list (see MemberList):
    # - :complete (the default): replaces it with a complete list, given as the list of members it includes
    # - :partial: replaces it with a partial list, given as the list of members it includes or as
    #   { include: [...], exclude: [...] }
    # - :edit: changes it for the members named, given as a list of members to include or as
    #   { include: [...], exclude: [...], forget: [...] }, and starts a partial list when the source has none. The rest
    #   of the member list is kept, and the members' nested member lists are edited the same way. A has_one's edit is
    #   its single member, recorded as a complete list. The shapes a Rails form submits, `*_attributes` for a tracked
    #   association and `*_ids`, are accepted (see Payload).
    # A member is a hash of its key and what the source says about it (see TrackedAssociation), or a saved record.
    # Where members are keyed by primary key, a hash without an id is a new member, and `'new' => token` gives it a
    # token of the caller's, which identifies it before it is saved (see AssociationConfig).
    # `precedence:` covers everything the call records, members' attributes included (see `record_data_entry`).
    # The attributes of an attribute group are recorded together, on the record and on members alike.
    # `expires_at:`, `expires_on:` and `expires_when:` expire what the call records, and a precedence passed with it
    # (see Expiring). Recording again replaces the expiry, and leaving them out clears it. With `:complete` or
    # `:partial`, the member list expires as a whole, and what it says about its members is recorded on them with the
    # same expiry. With `:edit`, the expiry goes to each member the call includes or excludes and to a precedence passed
    # with it, and not to the member list (see MemberList).
    # A part of the payload wrapped with `LaForge.with_settings` takes the wrapper's settings in place of the call's.
    # Once everything is recorded, expires what the recording fires (see ExpirySweep).
    def record_data_entries(attributes_hash, source, precedence: NOT_GIVEN, mode: :complete, expires_at: nil, expires_on: nil, expires_when: nil)
      raise ArgumentError, "Unknown mode #{mode.inspect}; pass :complete, :partial or :edit" unless %i[complete partial edit].include?(mode)

      where = "Recording #{record.class.name}"
      settings = RecordingSettings.given(precedence: precedence, expires_at: expires_at, expires_on: expires_on, expires_when: expires_when, source: source, where: where)
      RecordingSettings.assert_wrappers_valid!(attributes_hash.to_h, DataSource.normalize_source_id(source), where: where)
      edit = mode == :edit
      payload = Payload.translate(record.class, attributes_hash, (record unless record.new_record?), edit: edit, owner: record)
      self.class.assert_whole_groups!(payload.keys.reject { |attribute_name| associations.key?(attribute_name.to_s) }, where: where)
      RecordingSettings.assert_groups_alike!(record.class, payload, where: where)
      recorded_at = Time.current
      sweeping(DataSource.normalize_source_id(source) => recorded_at) do
        payload.each do |attribute_name, value|
          value, field_settings = settings.for(value)
          config = associations[attribute_name.to_s]
          config&.assert_no_match!(field_settings)
          if config && edit
            TrackedAssociation.new(record, config).edit(value, source, settings: field_settings)
          elsif config
            TrackedAssociation.new(record, config).record(value, source, settings: field_settings, partial: mode == :partial)
          else
            record_attribute(attribute_name, value, source, settings: field_settings, recorded_at: recorded_at)
          end
        end
      end
    end

    # Mark several data entries for destruction, so they are destroyed when the record is saved and a forge leaves them
    # out. To blank an attribute instead, record nil for it.
    # Optionally pass `attribute_names` to remove only the entries for those attributes, and `sources` to remove only
    # the entries from those sources. An attribute in a group removes the entries for its whole group.
    def remove_data_entries(attribute_names: nil, sources: nil)
      attribute_names = self.class.with_groups(attribute_names) unless attribute_names.nil?
      filter_data_entries_in_memory(attributes: attribute_names, sources: sources).each do |data_entry|
        data_entry.mark_for_destruction
      end
    end

    # Withdraws the source from this record, as when the source no longer provides it. Its attribute entries are marked
    # for destruction, as `remove_data_entries` marks them, and each of its member lists in tracked associations
    # withdraws every member it named, so the record's next forge withdraws the source from those members, down every
    # level. Each attribute falls back to the other sources' entries, and one no other source provides keeps its value.
    # The record's save writes it all, so withdrawing, forging and saving take one save. Precedence rules for the source
    # are kept.
    def withdraw_source(source)
      withdraw(DataSource.normalize_source_id(source))
      nil
    end

    # Withdraws the source from `members` of the tracked association `name`, as when the source no longer provides them.
    # The source's member list stops covering each one, so it no longer includes, excludes or keeps a tombstone of it,
    # and withdraws it when it included it, also by an inclusion that has expired. The source is withdrawn from each
    # member as `withdraw_source` withdraws it from a record, loading the members, and from their members at the
    # owner's next forge. At that forge, a member no other source includes is removed, and on one another source
    # includes, each attribute falls back to the other sources' entries, and one no other source provides keeps its
    # value. The owner's save writes it all. Members are given as records, key hashes, or tombstones. Raises for a
    # has_one or a source with a complete list, which covers every member, and for a member list that has expired as a
    # whole, which covers none.
    def withdraw_members(name, members, source)
      TrackedAssociation.new(record, self.class.association(name)).withdraw_members(Array.wrap(members), DataSource.normalize_source_id(source))
      nil
    end

    # Expires the source's entries on this record now, as when the source no longer provides the record. The entries are
    # kept, and forging leaves them out as it leaves out an entry whose expiry has fired (see Expiring). An entry that
    # has already expired keeps its expiry, so expiring again changes nothing. When the call expires an entry that was
    # waiting on another source, the entry no longer names that source, since the call ended it. The record's save writes
    # the expiries, so expiring, forging and saving take one save. Recording from the source again clears the expiry.
    # Expiring a member list removes no member. It also expires the source's entries on each member the member list
    # names, down every level, loading them. A forge of this record before the save forges those members, as it forges
    # every loaded member with an entry that stopped counting (see `TrackedAssociation.stopped_counting?`), so each
    # falls back to the other sources' values.
    # Pass `attributes` to expire only the entries for those attributes. An attribute in a group expires the source's
    # entries for its whole group, and a belongs_to expires its reference columns. Empty `attributes` expire nothing.
    # Raises InvalidAttributeName for a name that is not an attribute with a writer, a belongs_to or a tracked
    # association.
    # Without `clear`, an attribute no other source provides keeps its value, and the call returns nil. With `clear:
    # true`, the call also takes each attribute it expired an entry for, on the record and on each member it reached,
    # and returns it to its default when no entry that counts provides it any more (see `return_to_defaults`). It then
    # returns what it changed, as { record => { attribute name => default } }. A writer that raises stops the call at
    # that record (see WriterError).
    def expire_data_entries(source, attributes: nil, clear: false)
      names = attributes.nil? ? nil : self.class.with_groups(entry_names_to_expire(attributes))
      cleared = {} if clear
      expire_source_entries(DataSource.normalize_source_id(source), names, Time.current, cleared) # one time for every entry the call expires
      cleared
    end

    # Expires the source's inclusion or exclusion of each of `members` of the tracked association `name` now, as when
    # the source no longer provides them, and the source's entries on each member, down every level, loading the
    # members. The source's member list no longer covers them, so other sources decide their membership, and a member
    # only it included stays as a row no member list includes. At the owner's next forge each attribute of a member
    # falls back to the other sources' entries, and one no other source provides keeps its value. With `clear: true`,
    # the call returns those attributes to their defaults, as `expire_data_entries` does, and returns what it changed.
    # What is expired stays readable, as `source_values` shows, and recording the member from the source again replaces
    # the expiry. The owner's save writes the expiries. Members are given as records, key hashes, or tombstones. A
    # member the source's member list doesn't cover, or no longer does, keeps that, and only its entries are expired.
    # Raises for a has_one or a source with a complete list, which covers every member, so an expired inclusion would
    # exclude the member.
    def expire_members(name, members, source, clear: false)
      cleared = {} if clear
      TrackedAssociation.new(record, self.class.association(name)).expire_members(Array.wrap(members), DataSource.normalize_source_id(source), Time.current, cleared)
      cleared
    end

    # @api private
    # Expires at `at` the source's entries for `attribute_names`, or all of them when nil. Entries marked for destruction
    # are left out. For each of the source's member lists it expires, it also expires the source's entries on the
    # members that member list names (see `TrackedAssociation#expire_source_from`). With `cleared`, a hash, it then
    # returns the attributes it expired an entry for to their defaults (see `return_to_defaults`), on the record and on
    # those members.
    def expire_source_entries(source_id, attribute_names, at, cleared)
      expired = source_entries(source_id, attribute_names).filter_map do |data_entry|
        expire_on_its_own(data_entry, at)
        config = associations[data_entry.attribute_name]
        next data_entry unless config

        TrackedAssociation.new(record, config).expire_source_from(MemberList.new(data_entry.value).listed_keys(config), source_id, at, cleared)
        nil
      end
      return_to_defaults(expired, cleared) if cleared
    end

    # @api private
    # Records one attribute, without checking its group. A `belongs_to` is recorded as its reference columns (see
    # `reference_columns`). Raises for any other association LaForge does not track, an attribute with no writer, a
    # value wrapped with settings, and a value JSON cannot store.
    def record_attribute(attribute_name, value, source, settings: RecordingSettings::DEFAULT, recorded_at: Time.current)
      reflection = record.class.reflect_on_association(attribute_name)
      if reflection&.belongs_to?
        return reference_columns(reflection, value).each { |column, column_value| write_data_entry(column, column_value, source, settings: settings, recorded_at: recorded_at) }
      end

      assert_recordable!(attribute_name, where: "#{record.class.name}#record_data_entries", untracked: 'save it outside LaForge')
      RecordingSettings.assert_none_in!(value, where: "Recording #{record.class.name}##{attribute_name}")
      raise InvalidValue, "Cannot record #{value.class} for #{record.class.name}##{attribute_name}; values are stored as JSON, so record a string, number, boolean, date, nil, or an array or hash of those" unless DataEntry.storable?(value)

      write_data_entry(attribute_name, value, source, settings: settings, recorded_at: recorded_at)
    end

    # @api private
    # Yields, then expires what the recordings fire, with one sweep for each source of `times`, { source id => time }
    # (see ExpirySweep). Returns what the block returns.
    def sweeping(times)
      @sweeps = times.to_h { |source_id, at| [source_id, ExpirySweep.new(self, source_id, at)] }
      result = yield
      rows = waiting_rows unless @sweeps.empty?
      @sweeps.each_value { |sweep| sweep.run(rows) }
      result
    ensure
      @sweeps = nil
    end

    # @api private
    # Records `items`, what the record's owners keep pending for it, as [[source id, attributes, recorded_at, edit,
    # settings], ...], then expires what they fire, once for each source, at the earliest time of that source's items.
    # Returns whether each item recorded anything.
    def replay_pending(items)
      times = items.group_by { |source_id, *| DataSource.normalize_source_id(source_id) }.transform_values { |list| list.map { |_, _, recorded_at| recorded_at }.min }
      sweeping(times) do
        items.map { |source_id, attributes, recorded_at, edit, settings| record_pending(attributes, source_id, recorded_at, edit: edit, settings: settings) }
      end
    end

    # @api private
    # Records `attributes`, what the source's member list on the record's owner keeps pending for the record, as made at
    # `recorded_at`. The owner validated them when recording the member list. An attribute the record has a newer entry
    # for from the same source is left out, so an older member list does not undo it. With `edit`, nested member lists
    # are recorded as edits. `settings` cover everything recorded, nested member lists included, except a part wrapped
    # with settings of its own. What this records is made at `recorded_at` (see Expiring). Returns whether anything was
    # recorded.
    def record_pending(attributes, source, recorded_at, edit: false, settings: RecordingSettings::DEFAULT)
      newer = filter_data_entries_in_memory(sources: source).select { |entry| entry.recorded_at && entry.recorded_at > recorded_at }.map(&:attribute_name)
      attributes = attributes.except(*newer)

      @replaying = true
      attributes.each do |attribute_name, value|
        value, field_settings = settings.for(value)
        if (config = associations[attribute_name]) && edit && config.collection?
          TrackedAssociation.new(record, config).edit(value, source, settings: field_settings, recorded_at: recorded_at)
        elsif config
          TrackedAssociation.new(record, config).record(value, source, settings: field_settings, recorded_at: recorded_at)
        else
          write_data_entry(attribute_name, value, source, settings: field_settings, recorded_at: recorded_at)
        end
      end
      attributes.any?
    ensure
      @replaying = false
    end

    # @api private
    # Whether the record is recording what its owner's member lists kept pending for it (see `record_pending`)
    def replaying?
      @replaying == true
    end

    # @api private
    # Withdraws the source from the record in memory, as `withdraw_source` describes, and as the forge of its owner does
    # when the source's member list there excludes or has withdrawn it. Returns whether the source had any entry on the
    # record not marked for destruction.
    def withdraw(source_id)
      entries = source_entries(source_id)
      entries.each do |data_entry|
        if (config = associations[data_entry.attribute_name])
          withdraw_all(data_entry, config)
        else
          data_entry.mark_for_destruction
        end
      end
      entries.any?
    end

    # @api private
    # Writes the source's entry for the attribute in memory, with the settings' entry expiry, and the precedence rule
    # for the attribute, or its attribute group, when the settings give a precedence, and notes what was recorded for
    # the recording's sweep. `edited` is the key of the one member an edit named. Recording onto an entry marked for
    # destruction undoes the unsaved removal.
    def write_data_entry(attribute_name, value, source, settings: RecordingSettings::DEFAULT, recorded_at: Time.current, edited: nil)
      source_id = DataSource.normalize_source_id(source)
      data_entry = filter_data_entries_in_memory(attributes: attribute_name, sources: source_id).first
      first_entry = data_entry.nil?
      previous = data_entry&.value
      data_entry ||= record.data_entries.build(attribute_name: attribute_name, source_id: source_id)
      LaForge::ActiveRecord.set_marked_for_destruction(data_entry, false)
      before = data_entry.attributes.slice(*RECORDED_COLUMNS)
      data_entry.value = value
      settings.apply_to_entry(data_entry)
      note_recorded(data_entry, recorded_at, before)
      rule_name = self.class.group_of(attribute_name) || attribute_name.to_s
      rule = write_precedence_rule(rule_name, source_id, settings, made_at: (recorded_at if @replaying)) if settings.precedence_given?
      lists = compared_member_lists(attribute_name.to_s, previous, data_entry.value) if associations.key?(attribute_name.to_s)
      changed = provides_another_value?(attribute_name, previous, data_entry.value, lists, first_entry)
      sweep_of(source_id, recorded_at).note(rule_name, recorded_at, changed: changed, lists: lists, edited: edited)
      note_replayed(rule_name, recorded_at, [data_entry, rule]) if @replaying
    end

    # @api private
    # Notes, for `rows`, the entry and rule just written by replaying pending items made at `recorded_at`, a recording
    # from their expiry's source made between the pending items and the replay. That recording found nothing waiting,
    # since the rows did not exist yet. The source's entries for the attribute, attribute group or association show
    # when they were last recorded, and the earliest after `recorded_at` counts. A recording that changed nothing leaves
    # no trace.
    def note_replayed(rule_name, recorded_at, rows)
      attribute_names = self.class.attributes_of(rule_name)
      rows.compact.filter_map(&:expires_on_source_id).uniq.each do |trigger_id|
        later = filter_data_entries_in_memory(attributes: attribute_names, sources: trigger_id).filter_map(&:recorded_at).select { |time| time > recorded_at }.min
        sweep_of(trigger_id, later).note(rule_name, later, changed: true) if later
      end
    end

    # @api private
    # Returns the record's entries matching the filters, from the in-memory association: every saved
    # entry (loaded on first use), plus entries built but not yet saved and entries marked for destruction.
    def filter_data_entries_in_memory(attributes: nil, sources: nil)
      list = record.data_entries.to_a

      unless attributes.nil?
        attributes = Array.wrap(attributes).map(&:to_s)
        list.select! {|data_entry| attributes.include?(data_entry.attribute_name) }
      end

      unless sources.nil?
        source_ids = Array.wrap(sources).map {|source| DataSource.normalize_source_id(source) }
        list.select! {|data_entry| source_ids.include?(data_entry.source_id) }
      end

      return list
    end

    # @api private
    # Returns whether the change's source and the source it expires on provide matching values for its attribute, or for
    # every attribute of its group
    def matches_source?(row)
      self.class.attributes_of(row.attribute_name).all? do |attribute_name|
        entry = provided_entry(attribute_name, row.source_id)
        other = provided_entry(attribute_name, row.expires_on_source_id)
        entry && other && self.class.value_matcher(attribute_name).matches?(entry.value, other.value)
      end
    end

    private

    # Sets the entry's `recorded_at` and notes the change made again (see Expiring#remade) when this recording creates
    # the entry or changes its value or expiry, from what is saved or from `before`, the columns as they were in memory.
    # An expiry on a source that fired in memory and is set back as saved is a change too. A recording replayed from a
    # member list's pending items makes it at `recorded_at`.
    def note_recorded(data_entry, recorded_at, before)
      changed = before != data_entry.attributes.slice(*RECORDED_COLUMNS) || RECORDED_COLUMNS.any? { |column| data_entry.will_save_change_to_attribute?(column) }
      return unless data_entry.new_record? || changed

      data_entry.recorded_at = recorded_at
      data_entry.remade((recorded_at if @replaying))
    end

    # Returns the sweep of the source, added at `at` when the recording has none for it
    def sweep_of(source_id, at)
      @sweeps[source_id] ||= ExpirySweep.new(self, source_id, at)
    end

    # Returns whether `value`, recorded from a source for `attribute_name`, differs from `previous`, the value of the
    # source's entry for it before, which is when they don't match (see ValueMatcher). A source with no entry has no
    # previous value, so its `first_entry` differs. For a tracked association, `lists`, the source's member lists before
    # and after, differ when they cover some member differently (see `MemberList#same_recorded_coverage?`), whatever else
    # they hold, and a source with no member list covers no member, so its first one counts only when it covers some.
    def provides_another_value?(attribute_name, previous, value, lists, first_entry)
      return !lists.first.same_recorded_coverage?(associations[attribute_name.to_s], lists.last) if lists

      first_entry || !self.class.value_matcher(attribute_name).matches?(previous, value)
    end

    # Returns the rows a sweep can fire, which are the record's entries and rules with an expiry on a source
    def waiting_rows
      (record.data_entries.to_a + waiting_rules).select { |row| row.expires_on_source_id.present? }
    end

    # Returns the record's rules, or nothing when a saved record whose rules aren't loaded has none with an expiry on a
    # source, so a recording only loads them for a record that has such a rule
    def waiting_rules
      rules = record.precedence_rules
      rules.loaded? || record.new_record? || rules.where.not(expires_on_source_id: nil).exists? ? rules.to_a : []
    end

    # Returns the source's entry for the attribute, unless it is expired or marked for destruction, when the source
    # provides no value
    def provided_entry(attribute_name, source_id)
      filter_data_entries_in_memory(attributes: attribute_name, sources: source_id).find { |entry| !entry.marked_for_destruction? && !entry.expired? }
    end

    # Returns the source's member lists for the tracked association `name` before and after a recording, from
    # `previous` and `current`, their stored values. A source with no member list before covers no member.
    # A new member that the tombstone matcher matches to a tombstone is named by the tombstone's key in both, as the
    # next forge names it.
    def compared_member_lists(name, previous, current)
      association = TrackedAssociation.new(record, associations[name])
      before = previous.nil? ? MemberList.none : MemberList.new(previous)
      [association.recognized(before), association.recognized(MemberList.new(current))]
    end

    # Returns the source's entries matching `attribute_names`, or all of them when nil, without those marked for
    # destruction
    def source_entries(source_id, attribute_names = nil)
      filter_data_entries_in_memory(attributes: attribute_names, sources: source_id).reject(&:marked_for_destruction?)
    end

    # Has the member list in `data_entry`, the entry of the tracked association `config`, withdraw every member it named,
    # and clears the entry's expiry, so the next forge reads the withdrawals even when the member list had expired
    def withdraw_all(data_entry, config)
      data_entry.value = MemberList.new(data_entry.value).withdrawing_all(config)
      data_entry.assign_attributes(Expiring::NONE)
    end

    # Returns to its default (see `Forging#default_of`) the attribute of each of `entries`, the attribute entries a call
    # with `clear: true` expired, with the rest of its group, when no entry that counts provides any of the group any
    # more. A group the model's `laforged never_clear:` names any of is left alone, and so is an attribute with no
    # writer, as when its column was removed. The defaults are assigned through the writers as a forge assigns, so a
    # writer that raises gives a `WriterError` once the rest are assigned. Adds what changed, { attribute name =>
    # default }, to `cleared` under the record.
    def return_to_defaults(entries, cleared)
      return if entries.empty?

      LaForge::ActiveRecord.assert_never_clear_attributes!(record.class)
      provided = forging_entries.reject(&:marked_for_destruction?).map(&:attribute_name)
      defaults = entries.each_with_object({}) do |entry, result|
        group = self.class.with_groups(entry.attribute_name)
        next if group.intersect?(provided) || group.intersect?(self.class.never_clear)

        group.each { |attribute_name| result[attribute_name] ||= Default.new(default_of(attribute_name), entry) }
      end
      defaults.select! { |attribute_name, _| record.respond_to?("#{attribute_name}=") } # as `forged_entries` skips an entry left from a removed column
      defaults.reject! { |attribute_name, default| record.respond_to?(attribute_name) && record.public_send(attribute_name) == default.value }
      assign_forged(record, defaults.transform_values { |default| [default, default] }, defaults: true)
      cleared[record] = defaults.transform_values(&:value) if defaults.any?
    end

    # Expires the entry at `at` (see `Expiring#expire`). When that changes its expiry, it drops the source the entry was
    # waiting on, so the row does not name that source as what ended it.
    def expire_on_its_own(data_entry, at)
      data_entry.assign_attributes(expires_on_source_id: nil, expires_when: Expiring::CHANGES) if data_entry.expire(at)
    end

    # Returns, as strings, the names of the entries `expire_data_entries` expires for `attributes`. A belongs_to gives
    # its reference columns, and a tracked association or an attribute with a writer gives its own name. Raises as
    # `assert_recordable!` does.
    def entry_names_to_expire(attributes)
      Array.wrap(attributes).flat_map do |name|
        assert_recordable!(name, where: "#{record.class.name}#expire_data_entries", untracked: 'leave it out of attributes:')
        reflection = record.class.reflect_on_association(name)
        reflection&.belongs_to? ? reference_columns(reflection, nil).keys : [name.to_s]
      end
    end

    # Raises InvalidAttributeName unless `name` is a tracked association, a belongs_to or an attribute with a writer.
    # `where` names the call, and `untracked` says what else the caller can do with an association LaForge does not
    # track.
    def assert_recordable!(name, where:, untracked:)
      return if associations.key?(name.to_s)

      reflection = record.class.reflect_on_association(name)
      return if reflection&.belongs_to?
      raise InvalidAttributeName, "#{where}: #{record.class.name}##{name} is an association LaForge does not track. Declare it with `laforged associations:`, or #{untracked}" if reflection
      raise InvalidAttributeName, "#{where}: #{record.class.name} has no writer for #{name}. Pass an attribute it has a writer for" unless record.respond_to?("#{name}=")
    end

    # Returns { foreign_key => key, foreign_type => class name } for `target`, a record or nil, assigned to the
    # belongs_to `reflection`, foreign_type only when it is polymorphic. The key is the column `primary_key:` names, or
    # the target's primary key. Raises unless `target` is nil or a saved record of a class the association takes.
    def reference_columns(reflection, target)
      unless target.nil? || target.is_a?(::ActiveRecord::Base)
        raise InvalidValue, "#{record.class.name}##{reflection.name} must be recorded as a record or nil, not #{target.class}"
      end
      raise InvalidValue, "Cannot record an unsaved #{target.class.name} for #{record.class.name}##{reflection.name}" if target&.new_record?
      if target && !reflection.polymorphic? && !target.is_a?(reflection.klass)
        raise InvalidValue, "#{record.class.name}##{reflection.name} must be a #{reflection.klass.name}, not #{target.class.name}"
      end

      primary_key = reflection.polymorphic? ? target && reflection.association_primary_key(target.class) : reflection.association_primary_key
      columns = { reflection.foreign_key.to_s => target && target[primary_key] }
      columns[reflection.foreign_type.to_s] = target&.class&.polymorphic_name if reflection.polymorphic?
      columns
    end
  end
end
