module LaForge
  # `ExpirySweep` is used to expire what a recording from one source fires, once the recording is complete, so a group is
  # compared whole. `Recording#sweeping` keeps one for each source while the recording runs, or while pending items
  # replay, and each write notes what it recorded.
  class ExpirySweep
    # What one write recorded from the source, for the attribute, attribute group or association `rule_name`, at `at`:
    # - changed: whether it differs from the source's entry (see `Recording#provides_another_value?`)
    Recorded = Struct.new(:rule_name, :at, :changed, keyword_init: true)

    attr_reader :laforge, :source_id, :at

    def initialize(laforge, source_id, at)
      @laforge = laforge
      @source_id = source_id
      @at = at
      @recorded = []
    end

    def note(rule_name, at, changed:)
      @recorded << Recorded.new(rule_name: rule_name, at: at, changed: changed)
    end

    # Expires each of `rows` that waits on the source and whose trigger fires. Triggers that compare values go last,
    # since an expired entry provides no value, and each kind is read before any of it expires.
    def run(rows)
      events, states = rows.select { |row| row.trigger.waits_on?(row, source_id) }.partition { |row| !row.trigger.compares_values? }
      fire(events)
      fire(states)
    end

    # Returns what the sweep noted for the row's attribute, attribute group or association, or everything it noted for
    # a precedence rule for every attribute
    def recorded_for(row)
      return @recorded if row.attribute_name == PrecedenceRule::ANY_ATTRIBUTE

      rule_name = laforge.class.group_of(row.attribute_name) || row.attribute_name
      @recorded.select { |recorded| recorded.rule_name == rule_name }
    end

    private

    def fire(rows)
      rows.filter_map { |row| (at = row.trigger.fires_at(row, self)) && [row, at] }.each { |row, at| row.expire(at) }
    end
  end
end
