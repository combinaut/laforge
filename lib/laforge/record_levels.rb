module LaForge
  class << self
    # Names the records and attributes whose own precedence rules are skipped, for every laforged model without a
    # setting of its own (see `laforged skip_record_levels:`). It is the name (Symbol) of a public method the model
    # defines, called with the attribute's name, a Proc given the record and the attribute's name, or nil to skip none.
    # The name is a String, the one the attribute's rules are stored under: its attribute group's name for an attribute
    # in a group, and a tracked association's name for the association. A truthy value skips the record's rules for that
    # attribute and its rules for every attribute, the levels in `PrecedenceRule::RECORD_LEVELS`, so the model-wide and
    # global rules rank its sources. nil or false leaves the record's rules applying. The rules stay stored either way.
    attr_reader :skip_record_levels

    def skip_record_levels=(setting)
      assert_skip_record_levels!(setting, where: 'LaForge.skip_record_levels =')
      @skip_record_levels = setting
    end

    # @api private
    # Returns whether the record's own rules are skipped for `attribute_name`, by its model's own setting or else
    # `skip_record_levels`. A model's false skips none, whatever `skip_record_levels` says. A Symbol is checked by
    # `assert_skip_record_levels_method!` when the record's model is ranked, so it is called here unchecked.
    def skip_record_levels?(record, attribute_name)
      setting, = skip_record_levels_of(record.class)
      skip =
        case setting
        when nil, false then false
        when Symbol then record.public_send(setting, attribute_name)
        else setting.call(record, attribute_name)
        end
      skip ? true : false
    end

    # @api private
    # Raises when the setting that applies to `model` is a Symbol naming no public method the model defines taking the
    # attribute's name, which leaves out one answered through `method_missing`. `PrecedenceRule::Resolver` calls it once
    # for each model it ranks, before any record is asked, so a missing or mistaken method raises at the first ranking,
    # whether or not a record has rules of its own.
    def assert_skip_record_levels_method!(model)
      setting, origin = skip_record_levels_of(model)
      return unless setting.is_a?(Symbol)

      unless model.public_method_defined?(setting)
        raise ArgumentError, "#{origin} names #{setting.inspect}, which is not a public method #{model.name} defines. Define #{model.name}##{setting} as a public method " \
                             "taking the attribute's name, as one answered through method_missing is not called, or give #{model.name} a setting of its own with `laforged skip_record_levels:` (false to skip none)"
      end
      return if takes_arguments?(model.instance_method(setting).parameters, 1)

      raise ArgumentError, "#{origin} names #{setting.inspect}, but #{model.name}##{setting} does not take one argument, and it is called with the attribute's name. " \
                           "Define it as `def #{setting}(attribute_name)`"
    end

    # @api private
    # Raises unless the setting is nil, a Symbol or callable, or false where `model` is true, and for a lambda or other
    # callable that cannot take the record and the attribute's name. A Proc or Method is checked by its own parameters,
    # and another callable by those of its `call`. A Proc made with `proc` or a block takes any number of arguments, so
    # it is not checked.
    def assert_skip_record_levels!(setting, where:, model: false)
      unless setting.nil? || setting.is_a?(Symbol) || setting.respond_to?(:call) || (model && setting == false)
        raise ArgumentError, "#{where} takes a method name (Symbol) or a Proc given the record and the attribute's name, #{'false to skip none, ' if model}or nil, not #{setting.class} #{setting.inspect}"
      end
      return unless setting.respond_to?(:call) && !(setting.is_a?(Proc) && !setting.lambda?)
      return if takes_arguments?((setting.respond_to?(:parameters) ? setting : setting.method(:call)).parameters, 2)

      raise ArgumentError, "#{where} is called with the record and the attribute's name, but #{setting.inspect} does not take two arguments. " \
                           "Give it both, as ->(record, attribute_name) { ... }"
    end

    private

    # Returns the setting that applies to `model`, its own or else `skip_record_levels`, and where it was declared
    def skip_record_levels_of(model)
      own = model.laforge.skip_record_levels
      own.nil? ? [skip_record_levels, 'LaForge.skip_record_levels'] : [own, "#{model.name}'s laforged skip_record_levels:"]
    end

    # Returns whether a method or Proc with `parameters` can be called with `count` positional arguments and nothing else
    def takes_arguments?(parameters, count)
      required = parameters.count { |type, _| type == :req }
      optional = parameters.count { |type, _| type == :opt }
      required <= count && (required + optional >= count || parameters.any? { |type, _| type == :rest }) && parameters.none? { |type, _| type == :keyreq }
    end
  end
end
