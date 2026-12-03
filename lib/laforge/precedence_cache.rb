module LaForge
  # `PrecedenceCache` is used to cache the global and model-wide precedence rules, of the base rules and of each
  # ruleset, which rulesets are in use, which sources are inactive, and the sources `precedence_order` lists, for the
  # duration of a block, such as an import run or a page listing a record's fields, so each forge or call doesn't read
  # them again. A record's own rules are not cached, as they load with the record.
  #
  # Saving or destroying a rule, destroying a source, or saving a change to whether a source is active, inside the block
  # clears the cache, so later forges see the change. Saving any other change to a source, such as its key, clears only
  # the sources. A change that skips callbacks, such as `update_columns` or `update_all`, or is made by SQL or by another
  # process, is not seen until the outermost block ends.
  module PrecedenceCache
    KEY = :laforge_precedence_cache

    def self.with
      return yield if active?

      begin
        ActiveSupport::IsolatedExecutionState[KEY] = {}
        yield
      ensure
        ActiveSupport::IsolatedExecutionState.delete(KEY)
      end
    end

    def self.active?
      ActiveSupport::IsolatedExecutionState.key?(KEY)
    end

    # Returns the cached value for `key`, computing it with the block on a miss. Outside `with`, computes it every time.
    def self.fetch(key)
      store = ActiveSupport::IsolatedExecutionState[KEY]
      return yield unless store

      store.fetch(key) { store[key] = yield }
    end

    def self.delete(key)
      ActiveSupport::IsolatedExecutionState[KEY]&.delete(key)
    end

    def self.clear
      ActiveSupport::IsolatedExecutionState[KEY]&.clear
    end
  end

  # Caches the global and model-wide precedence rules, and the sources, while the block runs (see PrecedenceCache).
  # Nested calls share the outer cache.
  def self.with_precedence_cache(&block)
    PrecedenceCache.with(&block)
  end
end
