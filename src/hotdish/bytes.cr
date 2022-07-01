struct Slice(T)
  def +(other : Slice(T)) : Slice(T)
    Slice(T).new(size + other.size) { |index| index < size ? self[index] : other[index - size] }
  end
end
