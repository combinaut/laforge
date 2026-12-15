module LaForge
  # `AssociationConfig` is the configuration of a tracked association, derived from its reflection wherever it can be. A
  # has_one is tracked as a member list of at most one member.
  #
  # A member is named by its key, which is the first of these that applies:
  # - the columns given with `key:`
  # - the foreign keys of the records a join row references, with the type column of a polymorphic one
  # - the member's primary key, for a has_many
  # A has_one with none of these has no key, so every source lists the same single member.
  #
  # Where members are keyed by primary key, a member a source names without one is a new member. Member lists name it by
  # a placeholder key, `{ 'new' => token }`, until the owner is saved after the forge that builds it, and by its id
  # after. A token is a string that stands in for an id while a member has no row. A new member's placeholder key holds
  # one, and so does a removed member's tombstone key (below). The token identifies the new member, and lets the caller
  # reference it before it is saved. A caller that gives one, as `'new' => token`, can name the same new member again
  # before that save, and ask for the member a forge built for it (see `Inspection#new_member`). Without one, LaForge
  # makes a random token.
  #
  # A member keyed by primary key that a partial list excludes is removed like any other, and unless the exclusion has
  # `tombstone: false` (see MemberList), every member list then names it by a tombstone key, `{ 'tombstone' => token }`
  # (see Tombstone). `tombstone_matcher:` is a callable given a member a source lists and the tombstones' records, which
  # returns the record that member is, or nil. Only a has_many keyed by primary key takes one.
  #
  # Member order is written to `order_column:` when given, or else to the integer column the association scope orders
  # by, unless it identifies the member or its owner. `order_column: false` writes none.
  #
  # Declaring one reads no database, so a model loads before its database exists. `resolve!` derives the key and the
  # order column, from the member's class, its columns and the primary keys, and raises for a declaration they show is
  # wrong, such as an `order_column:` that is not an integer column. It runs at the first use of the model's tracked
  # associations (see `Record.associations`), once the member's `belongs_to` associations are all declared, or when
  # `LaForge.verify_declarations!` asks for it.
  class AssociationConfig
    # The field of a placeholder key, which names a new member until it has an id
    NEW_MEMBER = 'new'
    # The field of a tombstone's key, which names an excluded member whose row is gone
    TOMBSTONE = 'tombstone'

    attr_reader :owner_class, :name, :reflection, :tombstone_matcher

    def initialize(owner_class, name, key: nil, order_column: nil, tombstone_matcher: nil)
      @owner_class = owner_class
      @name = name.to_s
      @reflection = owner_class.reflect_on_association(name)

      raise ArgumentError, "#{owner_class.name} has no association named #{name}" unless reflection
      raise ArgumentError, "#{owner_class.name}##{name} must be a has_many or has_one without :through; track its join association instead" unless %i[has_many has_one].include?(reflection.macro) && !reflection.through_reflection?
      assert_no_composite_key_option!
      assert_tombstone_matcher_declarable!(tombstone_matcher) if tombstone_matcher

      @key_option = key
      @order_column_option = order_column
      @tombstone_matcher = tombstone_matcher
    end

    # Derives the key and the order column, once, and raises when the declaration is wrong in a way only the member's
    # class, its columns or a primary key shows. Sets nothing when it raises, so the next call checks again. Returns the
    # config.
    def resolve!
      return self if @key

      assert_single_owner_key!
      assert_member_belongs_to!
      key = Array.wrap(@key_option || derived_key.presence || (collection? ? klass.primary_key : nil)).map(&:to_s)
      assert_tombstone_matcher_keyed!(key) if tombstone_matcher
      order_column, order_descending = @order_column_option.nil? ? derived_order_column(key) : [given_order_column(@order_column_option, key), false]
      @order_column = order_column
      @order_descending = order_descending
      @key = key
      self
    end

    # Returns the member's key columns (see above)
    def key
      resolve!
      @key
    end

    def order_column
      resolve!
      @order_column
    end

    def order_descending
      resolve!
      @order_descending
    end

    def klass
      reflection.klass
    end

    def collection?
      reflection.collection?
    end

    # Returns the owner's members, as an array for a has_one too.
    def members_of(owner)
      reader = owner.association(name.to_sym).reader
      collection? ? reader.to_a : [reader].compact
    end

    # Returns the owner's members by key, without the rows missing a key value, which LaForge leaves alone. Raises
    # `DuplicateMemberKey` when several rows share a key, since a member list naming that key could mean any of them.
    def identified_members_of(owner)
      members = members_of(owner).reject { |record| blank_key?(record_key(record)) }.group_by { |record| record_key(record) }
      duplicated = members.select { |_, records| records.size > 1 }
      if duplicated.any?
        raise DuplicateMemberKey, "#{owner_class.name} #{owner.id}'s #{name} has several #{klass.name} rows with the same key: " \
                                  "#{duplicated.keys.map { |values| describe_key(values) }.join('; ')}. Remove the duplicates before forging"
      end

      members.transform_values(&:first)
    end

    # Returns `values`, a member's key as `key_of` or `record_key` returns it, as error messages name it:
    # - each key column with its value, such as `external_id "T-1"` or `id 7`
    # - `token "draft-1"` for a new member
    # - `tombstone "9f2c4e1a7b3d5f60"` for a tombstone, by its token
    # - "no key" for the single member of a has_one that has no key
    def describe_key(values)
      return "token #{values.last.inspect}" if values.first == NEW_MEMBER
      return "tombstone #{values.last.inspect}" if values.first == TOMBSTONE

      key.zip(values).map { |column, value| "#{column} #{value.inspect}" }.join(', ').presence || 'no key'
    end

    def blank_key?(key_values)
      key_values.any?(&:nil?)
    end

    def owner_foreign_key
      reflection.foreign_key.to_s
    end

    # Returns the value members point at the owner by, which is the column `primary_key:` names, or the owner's id
    def owner_key(owner)
      owner[reflection.active_record_primary_key]
    end

    # Whether `belongs_to`, a belongs_to on the member's model, points at the owner as the association does: by its
    # foreign key, at the column `primary_key:` names or the owner's id
    def pointed_at_by?(belongs_to)
      belongs_to.foreign_key.to_s == owner_foreign_key && belongs_to.association_primary_key(owner_class).to_s == reflection.active_record_primary_key.to_s
    end

    def owner_type_column
      reflection.type&.to_s
    end

    def nested_config(field)
      klass.respond_to?(:laforge) && klass.laforge.associations[field.to_s]
    end

    # Returns the member's key values, or ['new', token] for a new member and ['tombstone', token] for a tombstone
    def key_of(member)
      return [NEW_MEMBER, member[NEW_MEMBER]] if new_member?(member)
      return [TOMBSTONE, member[TOMBSTONE]] if tombstone?(member)

      key.map { |column| member[column] }
    end

    def key_hash(member)
      return member.slice(NEW_MEMBER) if new_member?(member)
      return member.slice(TOMBSTONE) if tombstone?(member)

      key.index_with { |column| member[column] }
    end

    def record_key(record)
      key.map { |column| record[column] }
    end

    # Returns `values`, a member's key as `key_of` or `record_key` returns it, as a precedence rule on that member
    # stores it in `member_key`, which is its key hash as JSON, such as `{"id":7}` or `{"tombstone":"9f2c4e1a7b3d5f60"}`
    def rule_key(values)
      hash = [NEW_MEMBER, TOMBSTONE].include?(values.first) ? { values.first => values.last } : key.zip(values).to_h # as `describe_key` tells them apart
      hash.to_json
    end

    # Whether members are keyed by their primary key, so a member named without one is new
    def primary_keyed?
      key == [klass.primary_key]
    end

    # Whether `member` is named by a placeholder key
    def new_member?(member)
      member.is_a?(Hash) && member.key?(NEW_MEMBER)
    end

    # Whether `member` is named by a tombstone key
    def tombstone?(member)
      member.is_a?(Hash) && member.key?(TOMBSTONE)
    end

    # Whether `member` is a new member or a tombstone, neither of which has a row to find by its key
    def unsaved?(member)
      new_member?(member) || tombstone?(member)
    end

    # Returns the attributes a member that does not exist is built with, which are its key, or none for a new member or
    # a tombstone.
    def build_attributes(member)
      unsaved?(member) ? {} : key_hash(member)
    end

    # Raises when `members`, the exclusions to record with a tombstone, include a member keyed by primary key and the
    # association has no `tombstone_matcher:`. An excluded member is removed, and only the matcher can recognize it when
    # a source lists it again.
    def assert_excludable!(owner, members)
      return unless primary_keyed? && !tombstone_matcher

      ids = members.reject { |member| tombstone?(member) }.map { |member| member[klass.primary_key] }
      return if ids.empty?

      raise ArgumentError, "Cannot exclude #{klass.name} #{ids.join(', ')} from #{owner_class.name} #{owner.id.inspect}'s #{name}: excluding it removes it per `dependent:`, " \
                           "and without a tombstone_matcher LaForge could not recognize it when a source lists it again, so it would come back. " \
                           "Declare tombstone_matcher: on #{owner_class.name}'s #{name}, a callable given the listed #{klass.name} and the excluded ones " \
                           "that returns the one it is, or nil, such as " \
                           "`laforged associations: { #{name}: { tombstone_matcher: ->(#{klass.model_name.element}, tombstones) { tombstones.find { |tombstone| ... } } } }`. " \
                           'Or exclude it with tombstone: false, to remove it and have the forge add it back when a source lists it again, unless another source\'s exclusion still stops it'
    end

    # Returns [key hash, attributes] for each of `members`, where the attributes are what the source says about the
    # member besides its key. Raises when a member is invalid or listed twice. A member is one of:
    # - a hash of its key and attributes, nested tracked associations included. Where members are keyed by primary key,
    #   a hash without one is a new member, whose placeholder key holds the token it gives as 'new', or a random one.
    # - a saved record, which gives only its key
    # - a tombstone, or its `to_h`, which gives only its key and can only be named
    # A has_one takes one member, or nil for none, in place of the list. Options:
    # - `attributes: false`: for members that can only be named, such as exclusions
    # - `edit: true`: for members of edits, whose nested lists are validated as edits too
    def normalize_members(members, attributes: true, edit: false)
      unless collection?
        unless members.nil? || members.is_a?(Hash) || members.is_a?(::ActiveRecord::Base) || (members.is_a?(Array) && members.size <= 1)
          raise ArgumentError, "#{owner_class.name}##{name} must be recorded as one member or nil"
        end

        members = Array.wrap(members)
      end
      raise ArgumentError, "#{owner_class.name}##{name} must be recorded as an array of members" unless members.is_a?(Array)

      normalized = members.map { |member| normalize_member(member, attributes: attributes, edit: edit) }
      repeated = normalized.map { |key_hash, _| key_of(key_hash) }.tally.select { |_, count| count > 1 }.keys
      raise ArgumentError, "#{owner_class.name}##{name} lists the same member more than once (#{repeated.map { |values| describe_key(values) }.join('; ')})" if repeated.any?

      normalized
    end

    # Returns [[action, member, tombstone], ...] for a source's edits, given as a list of members to include or as
    # { include: [...], exclude: [...], forget: [...] }, with `tombstone: false` for exclusions that keep nothing once
    # they remove their member (see `tombstone_option`). `tombstone` is that option, true unless given. Raises for a
    # has_one.
    def edits(value)
      raise ArgumentError, "#{owner_class.name}##{name} is a has_one, which takes a complete list" unless collection?

      lists = value.is_a?(Hash) ? value.to_h.stringify_keys : { 'include' => value }
      unknown = lists.keys - %w[include exclude forget tombstone]
      raise ArgumentError, "#{owner_class.name}##{name} edits are a list of members, or { include:, exclude:, forget:, tombstone: }, not #{unknown.join(', ')}" if unknown.any?

      tombstone = tombstone_option(lists)
      lists.except('tombstone').flat_map do |action, members|
        raise ArgumentError, "#{owner_class.name}##{name}: LaForge.with_settings can wrap each member, or the association's whole value, not the #{action} list" if RecordingSettings.wrapped?(members)
        raise ArgumentError, "#{owner_class.name}##{name} edits must list members as an array for #{action}" unless members.is_a?(Array)

        members.map { |member| [action.to_sym, member, tombstone] }
      end
    end

    # Returns the `tombstone:` option of `lists`, a partial list or edits given as a hash, which is true by default.
    # False is for exclusions that keep neither a tombstone nor the exclusion once a forge has removed their member, so a
    # later forge adds the member back when a source lists it, whatever that source's precedence, unless another
    # source's exclusion or tombstone still stops it. Raises for any other value.
    # It is named for what would otherwise stop lower precedence sources from adding the member back, a tombstone for a
    # member keyed by primary key, and the exclusion itself for a member keyed by its columns, which never gets one.
    def tombstone_option(lists)
      tombstone = lists.fetch('tombstone', true)
      return tombstone if [true, false].include?(tombstone)

      raise ArgumentError, "#{owner_class.name}##{name}: pass tombstone: true, the default, or false, not #{tombstone.inspect}. " \
                           "With false, the forge adds the excluded members back when a source lists them again, unless another source's exclusion still stops it"
    end

    # Raises when a member references a record that does not exist, or is named by an id that is not one of the owner's
    # members.
    def assert_references_exist!(owner, members)
      assert_members_of!(owner, members) if primary_keyed?
      reference_reflections.each do |reference|
        foreign_key = reference.foreign_key.to_s
        ids = members.map { |member| member[foreign_key] }.compact.uniq
        missing = ids - existing_reference_ids(reference, ids)
        raise ::ActiveRecord::RecordNotFound, "Couldn't find #{reference.klass.name} with #{reference.association_primary_key} #{missing.join(', ')} for #{owner_class.name}##{name}" if missing.any?
      end
    end

    # Raises for `settings` that expire on a match, given to the source's precedence rule on the association, which has
    # no value to compare. `instead` says what the caller should change.
    def assert_no_match!(settings, instead:)
      return unless settings.trigger.compares_values?

      raise ArgumentError, "#{owner_class.name}##{name} is a tracked association, whose precedence rule has no value to match, so expires_when: :matches can't expire it. #{instead}"
    end

    # Raises for `settings`, a member's, that give a precedence expiring on a match, when `attributes`, the member's
    # fields, name a nested tracked association without a wrapper of their own, whose precedence rule takes them
    def assert_no_match_below!(attributes, settings)
      return unless settings.precedence_given? && settings.trigger.compares_values?

      (attributes || {}).each do |field, value|
        next if RecordingSettings.wrapped?(value)

        nested_config(field)&.assert_no_match!(settings, instead: "Wrap the member's #{field} with LaForge.with_settings of its own, or give the member's precedence expires_when: :changes or :records.")
      end
    end

    # Returns `members` without those whose referenced record does not exist
    def drop_dangling(members)
      reference_reflections.inject(members) do |list, reference|
        foreign_key = reference.foreign_key.to_s
        ids = list.map { |member| member[foreign_key] }.compact.uniq
        existing = existing_reference_ids(reference, ids)
        list.select { |member| member[foreign_key].nil? || existing.include?(member[foreign_key]) }
      end
    end

    private

    def normalize_member(member, attributes:, edit:)
      member = member_hash(member, attributes: attributes)
      assert_key_unwrapped!(member)
      return named_tombstone(member, attributes: attributes) if tombstone?(member)

      member = keyed_member(member, attributes: attributes)
      member.each { |field, value| assert_attribute!(field, value, attributes: attributes, edit: edit) }
      assert_whole_groups!(member) if attributes
      assert_key!(member) unless new_member?(member)
      [key_hash(member), member.except(*key, NEW_MEMBER)]
    end

    # Returns `member`, a saved record, a Tombstone or a hash, as a hash with string keys. A record gives its key hash.
    # Raises for a record of another model, and for an unsaved one, saying to pass its attributes as a hash only when
    # `attributes` allows a new member.
    def member_hash(member, attributes:)
      if member.is_a?(::ActiveRecord::Base)
        raise InvalidValue, "#{owner_class.name}##{name} members must be #{klass.name} records, not #{member.class.name}" unless member.is_a?(klass)
        if member.new_record?
          raise InvalidValue, "Cannot list an unsaved #{klass.name} in #{owner_class.name}##{name}; save it first, or pass its attributes as a hash" if attributes
          raise InvalidValue, "Cannot name an unsaved #{klass.name} in #{owner_class.name}##{name}; save it first, then pass the record or its #{klass.primary_key}"
        end

        member = key_hash(member)
      end
      member = member.to_h if member.is_a?(Tombstone)
      member.to_h.stringify_keys
    end

    # Raises for a wrapper (see RecordingSettings) around a member's key column, placeholder key or tombstone token,
    # which cannot carry settings
    def assert_key_unwrapped!(member)
      (key + [NEW_MEMBER, TOMBSTONE]).each do |column|
        next unless RecordingSettings.wrapped?(member[column])

        raise ArgumentError, "#{owner_class.name}##{name}: LaForge.with_settings around #{column}, part of a member's key, which cannot carry settings; wrap the whole member instead"
      end
    end

    # Returns [key hash, no attributes] for a tombstone, which can only be named. Raises when `attributes` is true.
    def named_tombstone(member, attributes:)
      raise ArgumentError, "A tombstone in #{owner_class.name}##{name} can only be forgotten, after which the forge adds the member back when a source lists it again, unless another source's exclusion still stops it; it has no row to include or exclude" if attributes

      [member.slice(TOMBSTONE), {}]
    end

    # Returns `member` with its key values cast to the key columns' types, and, when it is a new member, with the token
    # it gives as 'new' or a random one. Raises for a new member when `attributes` is false, since it can only be named
    # by its primary key, and for a token `assert_placeholder_key!` refuses.
    def keyed_member(member, attributes:)
      key.each { |column| member[column] = klass.type_for_attribute(column).cast(member[column]) if member.key?(column) } # ids from params are strings
      assert_placeholder_key!(member) if member.key?(NEW_MEMBER)
      return member unless primary_keyed? && member[klass.primary_key].nil?

      raise ArgumentError, "#{owner_class.name}##{name} members are named here by #{klass.primary_key}, so a new member can't be named until it is saved. Pass the saved #{klass.name} record, or its #{klass.primary_key}" unless attributes

      member.key?(NEW_MEMBER) ? member : member.merge(NEW_MEMBER => SecureRandom.hex(8))
    end

    # Raises for the token `member` gives as 'new' unless members are keyed by primary key, the member gives no primary
    # key with it, and the token is a non-blank String
    def assert_placeholder_key!(member)
      token = member[NEW_MEMBER]
      unless primary_keyed?
        reason = key.any? ? "members are keyed by #{key.join(', ')}, so a new member is named by that" : 'has a single member with no key, which nothing names'
        raise ArgumentError, "#{owner_class.name}##{name} #{reason}, not by '#{NEW_MEMBER}'. Remove '#{NEW_MEMBER}' from the member"
      end
      unless member[klass.primary_key].nil?
        raise ArgumentError, "#{owner_class.name}##{name} names a member by both #{klass.primary_key} #{member[klass.primary_key].inspect} and the token #{token.inspect}. " \
                             "Name a member that exists by its #{klass.primary_key}, or a new member by '#{NEW_MEMBER}'"
      end
      return if token.is_a?(String) && token.present?

      raise ArgumentError, "#{owner_class.name}##{name}: a token must be a non-blank String, not #{token.inspect}. " \
                           "Pass '#{NEW_MEMBER}' => a String that names only this new member, such as SecureRandom.uuid, or leave '#{NEW_MEMBER}' out for LaForge to generate one"
    end

    # Raises unless `field` of a member is its key, its placeholder key, or, when `attributes` is true, a nested tracked
    # association or a column LaForge can record. The column must not be the member's primary key, its link to the
    # owner or the order column, and `value` must be storable. A wrapper may go around all of `value`, as a nested list
    # or an attribute's whole value may be wrapped, but not part of an attribute's value. A nested list's members keep
    # theirs, for `assert_nested_list!` to check where they are.
    def assert_attribute!(field, value, attributes:, edit:)
      return if (field == NEW_MEMBER && primary_keyed?) || key.include?(field)

      value, settings = RecordingSettings::DEFAULT.for(value)
      nested = nested_config(field)
      nested&.assert_no_match!(settings, instead: "Leave precedence: out of the wrapper on #{field}, or give it expires_when: :changes or :records.") if settings.precedence_given?
      RecordingSettings.assert_none_in!(value, where: "#{klass.name}##{field} on members of #{owner_class.name}##{name}") unless nested
      if !attributes
        raise ArgumentError, "#{owner_class.name}##{name} members are named here by key only (#{key.join(', ')}), not #{field}"
      elsif nested # validated now, recorded on the member when a forge of the owner includes it
        assert_nested_list!(nested, value, edit: edit)
      elsif field == klass.primary_key || field == owner_foreign_key || field == owner_type_column || !klass.column_names.include?(field)
        raise InvalidAttributeName, "Cannot set #{field} on #{klass.name} members of #{owner_class.name}##{name}"
      elsif field == order_column
        raise ArgumentError, "Cannot set #{field} on #{klass.name} members of #{owner_class.name}##{name}; LaForge writes it from the order of the list"
      elsif !DataEntry.storable?(value)
        raise InvalidValue, "Cannot record #{value.class} for #{field} on #{klass.name} members of #{owner_class.name}##{name}; values are stored as JSON, so record a string, number, boolean, date, nil, or an array or hash of those"
      end
    end

    # Raises when `value`, a member's list for the nested tracked association `nested`, is invalid. A collection's list
    # in an edit is validated as edits. Each member is read without its own wrapper, as recording reads it, so a wrapper
    # anywhere else in the member, such as around its key, raises now rather than when a forge records it. So does a
    # member's wrapper whose precedence would expire on a match on a tracked association below it.
    def assert_nested_list!(nested, value, edit:)
      unwrap = lambda do |member|
        unwrapped, settings = RecordingSettings::DEFAULT.for(member)
        nested.assert_no_match_below!(unwrapped, settings) if unwrapped.is_a?(Hash)
        unwrapped
      end
      if edit && nested.collection? && !value.nil?
        nested.edits(value).each { |action, nested_member, _| nested.normalize_members([unwrap.(nested_member)], attributes: action == :include, edit: true) }
      else
        nested.normalize_members(value.is_a?(Array) ? value.map(&unwrap) : unwrap.(value))
      end
    end

    # Raises unless the member's attributes include every attribute of each attribute group of the member model they
    # touch, all wrapped with the same settings or none
    def assert_whole_groups!(member)
      return unless klass.respond_to?(:laforge)

      fields = member.keys.reject { |field| field == NEW_MEMBER || key.include?(field) || nested_config(field) }
      klass.laforge.assert_whole_groups!(fields, where: "#{klass.name} members of #{owner_class.name}##{name}")
      RecordingSettings.assert_groups_alike!(klass, member.slice(*fields), where: "#{klass.name} members of #{owner_class.name}##{name}")
    end

    # Raises unless the member has a value for each key column
    def assert_key!(member)
      missing = key - member.keys
      raise ArgumentError, "#{owner_class.name}##{name} members must include their key (#{missing.join(', ')} missing)" if missing.any?
      raise ArgumentError, "#{owner_class.name}##{name} members must have a value for each key column (#{key.join(', ')})" if blank_key?(key_of(member))
    end

    def assert_members_of!(owner, members)
      ids = members.reject { |member| new_member?(member) }.map { |member| member[klass.primary_key] }
      return if ids.empty?

      own = owner.new_record? ? [] : owner.association(name.to_sym).scope.where(klass.primary_key => ids).pluck(klass.primary_key)
      foreign = ids - own
      return if foreign.empty?

      raise InvalidValue, "#{klass.name} #{foreign.join(', ')} #{foreign.size == 1 ? 'is not one' : 'are not'} of #{owner_class.name} #{owner.id.inspect}'s #{name}. " \
                          "LaForge does not move records between owners or create a member with a given #{klass.primary_key}; " \
                          "name a new member without one, or reassign the record outside LaForge first"
    end

    # Raises unless `tombstone_matcher` responds to call and the association is a has_many, which `resolve!` checks is
    # keyed by primary key
    def assert_tombstone_matcher_declarable!(tombstone_matcher)
      raise ArgumentError, "#{owner_class.name}##{name} tombstone_matcher: must respond to call, as a lambda does" unless tombstone_matcher.respond_to?(:call)
      raise_unused_tombstone_matcher('it is a has_one, which takes complete lists, so nothing is explicitly excluded from it') unless collection?
    end

    # Raises unless `key` is the member's primary key
    def assert_tombstone_matcher_keyed!(key)
      return if key == [klass.primary_key]

      raise_unused_tombstone_matcher("its members are keyed by #{key.join(', ')}, so an exclusion names something that outlasts the row")
    end

    def raise_unused_tombstone_matcher(reason)
      raise ArgumentError, "#{owner_class.name}##{name} does not use a tombstone_matcher: #{reason}. Remove tombstone_matcher:"
    end

    # Raises when the association declares several columns with `primary_key:`, `query_constraints:` or `foreign_key:`
    def assert_no_composite_key_option!
      option = composite_key_option
      raise_composite_owner_key("#{option}: #{reflection.options[option].inspect}") if option
    end

    # Raises unless the member's model declares a belongs_to that points at the owner as the association does (see
    # `pointed_at_by?`), which destroying a member finds its owner through (see `TrackedAssociation.forgetting_destroyed`),
    # naming the belongs_to to add
    def assert_member_belongs_to!
      return if klass.reflect_on_all_associations(:belongs_to).any? { |belongs_to| pointed_at_by?(belongs_to) }

      by = " with primary_key: :#{reflection.options[:primary_key]}" if reflection.options[:primary_key]
      raise ArgumentError, "#{owner_class.name}##{self.name} has #{klass.name} members, which declare no belongs_to on #{owner_foreign_key}#{by}, so destroying one can't find its owner. " \
                           "Add `#{member_belongs_to}` to #{klass.name}"
    end

    # Returns the belongs_to for the member's model to declare, named after the owner, or after its `primary_key:` column
    # when the member's model already has an association by the owner's name
    def member_belongs_to
      polymorphic = reflection.options[:as]
      primary_key = reflection.options[:primary_key]
      name = (polymorphic || owner_class.model_name.element).to_s
      renamed = primary_key && klass.reflect_on_association(name.to_sym)
      name = "#{name}_by_#{primary_key}" if renamed
      options = []
      options << 'polymorphic: true' if polymorphic
      options << "class_name: '#{owner_class.name}'" if renamed && !polymorphic
      options << "foreign_key: :#{owner_foreign_key}" unless owner_foreign_key == "#{name}_id"
      options << "foreign_type: :#{reflection.type}" if renamed && polymorphic
      options << "primary_key: :#{primary_key}" if primary_key
      "belongs_to :#{name}#{options.map { |option| ", #{option}" }.join}"
    end

    # Raises when members point at the owner by several columns, through a composite primary key, `query_constraints`,
    # `primary_key:` or `foreign_key:`
    def assert_single_owner_key!
      return unless reflection.active_record_primary_key.is_a?(Array) || reflection.foreign_key.is_a?(Array)

      option = composite_key_option
      raise_composite_owner_key(option ? "#{option}: #{reflection.options[option].inspect}" : "#{owner_class.name}'s composite primary key")
    end

    def composite_key_option
      %i[primary_key query_constraints foreign_key].find { |name| reflection.options[name].is_a?(Array) }
    end

    def raise_composite_owner_key(declared)
      raise ArgumentError, "#{owner_class.name}##{name} links its members by a composite key (#{declared}), which LaForge does not track. " \
                           'Track an association linked by one owner column, or save this one outside LaForge'
    end

    # Returns the foreign keys of the member's belongs_to associations other than the owner's, which key a join member.
    # A polymorphic one adds its type column, since records of two models can share an id. Raises for a member whose
    # `query_constraints` make those foreign keys composite.
    def derived_key
      references = klass.reflect_on_all_associations(:belongs_to)
      if references.any? { |reference| reference.foreign_key.is_a?(Array) }
        raise ArgumentError, "#{owner_class.name}##{name}: #{klass.name} declares query_constraints, so its belongs_to foreign keys are composite and LaForge cannot derive a member key from them. " \
                             "Declare key: on #{owner_class.name}'s #{name}, naming the columns that identify a member"
      end

      references = references.reject { |reference| reference.foreign_key.to_s == owner_foreign_key }
      references.flat_map { |reference| reference.polymorphic? ? [reference.foreign_key.to_s, reference.foreign_type.to_s] : [reference.foreign_key.to_s] }
    end

    def reference_reflections
      klass.reflect_on_all_associations(:belongs_to).select { |reference| !reference.polymorphic? && key.include?(reference.foreign_key.to_s) }
    end

    def existing_reference_ids(reference, ids)
      return [] if ids.empty?

      reference.klass.where(reference.association_primary_key => ids).pluck(reference.association_primary_key)
    end

    # Returns the `order_column:` given, or nil for false. Raises unless it is an integer column of the member that does
    # not identify the member or its owner.
    def given_order_column(column, key)
      return if column == false

      column = column.to_s
      where = "#{owner_class.name}##{name} order_column: #{column.inspect}"
      raise ArgumentError, "#{where} is not a column of #{klass.table_name}; name an integer column to write member order to, or pass false for none" unless klass.columns_hash.key?(column)
      raise ArgumentError, "#{where} is a #{klass.columns_hash[column].type} column; member order is written as an integer, so name an integer column" unless klass.columns_hash[column].type == :integer
      raise ArgumentError, "#{where} identifies the member or its owner, so writing order to it would change which record it is; name another integer column" if identifying_columns(key).include?(column)

      column
    end

    # Returns [column, descending] for the first integer column the association scope orders by that does not identify
    # the member or its owner, or nil. A scope that takes the owner, or orders by an expression such as `Arel.sql`,
    # gives none.
    def derived_order_column(key)
      scope = reflection.scope
      return unless scope&.arity&.zero?

      relation = klass.unscoped.instance_exec(&scope)
      columns = relation.order_values.filter_map do |value|
        case value
        when Symbol, String then [value.to_s, false]
        when Arel::Nodes::Ordering then [value.expr.name.to_s, value.descending?] if value.expr.respond_to?(:name)
        end
      end

      columns.find { |column, _| identifying_columns(key).exclude?(column) && klass.columns_hash[column]&.type == :integer }
    end

    # The member's primary key, the columns of `key`, and the columns pointing back at its owner
    def identifying_columns(key)
      key + [klass.primary_key, owner_foreign_key, owner_type_column].compact
    end
  end
end
