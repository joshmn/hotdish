require "sqlite3"

class SQLite3::Statement
  protected def do_close
    # finalize returns the last execution error, which exec already reported.
    LibSQLite3.finalize(self)
  end
end
