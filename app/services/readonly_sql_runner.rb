# Executes already-validated LLM-generated SQL inside a READ ONLY
# transaction with a statement timeout. Shared by StatBot and the
# newsletter writer; callers run QuerySqlValidator first and decide how to
# surface failures (PG::ReadOnlySqlTransaction, ActiveRecord::StatementInvalid).
class ReadonlySqlRunner
  DEFAULT_TIMEOUT_MS = 5000

  def self.run(sql, timeout_ms: DEFAULT_TIMEOUT_MS)
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.execute("SET LOCAL statement_timeout = '#{timeout_ms.to_i}'")
      ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
      ActiveRecord::Base.connection.exec_query(sql).to_a
    end
  end
end
