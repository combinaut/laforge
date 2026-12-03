module LaForge
  # `PendingWrites` is used to hold a laforged record's pending writes, and to make them once the record is saved.
  # Pending writes are the writes forges of the record have decided on but left for its next save to make:
  # - removing the members they no longer include, per the association's dependent option
  # - naming the members they created by their new ids in the member lists
  # - deleting the entries they withdrew from members, which the save takes from the members (see
  #   `take_withdrawn_entries`)
  # A member a forge removes stays in the pending writes until the save, so a later forge can include it again.
  class PendingWrites
    def initialize(record)
      @record = record
      @marked_members = []
      @replaced_members = []
      @withdrawn_entries = []
      @created_members = {}
      @recognized_members = {}
    end

    # Adds the removal of a collection member a forge no longer includes, as assigning the collection without it would,
    # per the association's dependent option:
    # - :destroy, :destroy_async: marked for destruction, so the record's save destroys it
    # - :delete_all: deleted without callbacks once the record is saved
    # - otherwise: detached once the record is saved, by nullifying its foreign key and saving it without validation
    def remove(config, member)
      if %i[destroy destroy_async].include?(config.reflection.options[:dependent])
        member.mark_for_destruction
        @marked_members << member
      else
        remove_on_save(config, member)
      end
    end

    # Adds the removal of a member a forge replaced or dropped once the record is saved, per the association's dependent
    # option (see `write!`), so forging alone writes nothing
    def remove_on_save(config, member)
      @replaced_members << [config, member]
    end

    # Returns the members of the tracked association that pending writes remove with `remove_on_save`, which a later
    # forge can include again
    def removed_members(config)
      @replaced_members.select { |removed, _| removed.equal?(config) }.map(&:last)
    end

    # Drops the removal of `member` from the pending writes when a forge includes it again, and returns whether there
    # was one. A member the application marked for destruction itself is left marked.
    def cancel_removal(config, member)
      marked = @marked_members.reject! { |marked_member| marked_member.equal?(member) } # nil when nothing was removed
      LaForge::ActiveRecord.set_marked_for_destruction(member, false) if marked
      replaced = @replaced_members.reject! { |_, replaced_member| replaced_member.equal?(member) }
      !(marked || replaced).nil?
    end

    # Returns the members forges built for a tracked association and the record has not saved yet, by key (see
    # AssociationConfig)
    def created_members(config)
      @created_members[config.name] ||= {}
    end

    # Returns the placeholder keys of the new members a forge named by a tombstone's key (see
    # `TrackedAssociation#recognize_tombstones`), as { ['new', token] => ['tombstone', token] }, each key as
    # `AssociationConfig#key_of` returns it, so the member built for the tombstone's key is still found by the
    # placeholder key its source gave
    def recognized_members(config)
      @recognized_members[config.name] ||= {}
    end

    # Returns { association name => { token => member } } for the new members forges built and the record has not saved
    # yet, by the token of the placeholder key a source named each one by
    def new_members
      @created_members.to_h do |name, created|
        recognized = (@recognized_members[name] || {}).transform_values { |key| created[key] }.compact
        [name, recognized.merge(created).select { |(field, _), _| field == AssociationConfig::NEW_MEMBER }.transform_keys(&:last)]
      end
    end

    # Takes from the record's loaded members, down every level, their saved entries marked for destruction, as a forge
    # marks the entries of a source it withdraws from a member, so the record's save deletes them in one statement
    # rather than each member's save one at a time. Members the save destroys are left out, with their entries.
    def take_withdrawn_entries
      @withdrawn_entries.concat(withdrawn_member_entries(@record))
    end

    # Makes the pending writes, once the record is saved:
    # - names the members forges created by their new ids in the member lists
    # - deletes the entries taken from its members, publishing CHANGED for each (see DataEntry)
    # - removes the members they replaced or dropped, per the association's dependent option, skipping any never saved
    def write!
      name_created_members
      delete_withdrawn_entries
      @marked_members = []
      remove_replaced_members
    end

    private

    def name_created_members
      @created_members.each { |name, created| TrackedAssociation.new(@record, @record.class.laforge.association(name)).name_created(created) }
      @created_members = {}
    end

    def delete_withdrawn_entries
      if @withdrawn_entries.any?
        @withdrawn_entries.each { |entry| DataEntry.publish_change(entry, value_was: entry.value, value: nil, destroyed: true) }
        DataEntry.where(id: @withdrawn_entries.map(&:id)).delete_all
      end
      @withdrawn_entries = []
    end

    def remove_replaced_members
      @replaced_members.each { |config, member| remove_now(config, member) unless member.new_record? }
      @replaced_members = []
    end

    # Removes a saved member a forge replaced or dropped, per the association's dependent option, as `remove` describes
    def remove_now(config, member)
      case config.reflection.options[:dependent]
      when :destroy, :destroy_async then member.destroy!
      when :delete, :delete_all
        if config.collection?
          @record.association(config.name.to_sym).delete(member) # without callbacks, as `member.delete`, and keeping a counter cache current
        else
          member.delete
        end
      else
        member[config.owner_foreign_key] = nil
        member[config.owner_type_column] = nil if config.owner_type_column
        member.save!(validate: false)
        @record.association(config.name.to_sym).target.delete(member) if config.collection?
      end
    end

    # Returns the saved entries marked for destruction on the loaded members of `record`, down every level, taking each
    # out of its member's loaded entries, so the member's save leaves it to `delete_withdrawn_entries`
    def withdrawn_member_entries(record)
      record.class.laforge.declared_associations.each_key.flat_map do |name| # not resolved, which only a forge or a recording should do
        association = record.association(name.to_sym)
        next [] unless association.loaded?

        Array.wrap(association.target).reject(&:marked_for_destruction?).flat_map do |member|
          entries = member.association(:data_entries)
          taken = entries.loaded? ? entries.target.select { |entry| entry.marked_for_destruction? && entry.persisted? } : []
          entries.target.reject! { |entry| taken.include?(entry) }
          taken + withdrawn_member_entries(member)
        end
      end
    end
  end
end
