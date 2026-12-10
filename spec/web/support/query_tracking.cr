class Fiber
  property web_render_queries : Array(String)?
end

class DB::Statement
  def_around_query_or_exec do |_args|
    Fiber.current.web_render_queries.try(&.push(@command))
    yield
  end
end

module WebSpec
  def self.without_queries(&)
    queries = [] of String
    previous = Fiber.current.web_render_queries
    Fiber.current.web_render_queries = queries
    result = yield
    queries.should be_empty, "rendering executed SQL: #{queries.join("; ")}"
    result
  ensure
    Fiber.current.web_render_queries = previous
  end
end
