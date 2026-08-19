class OrderProcessor
  def process(order, flag, a, b, c)
    if flag
      total = order.subtotal + order.tax + order.shipping
      order.discount_total = total
      order.recalculate!
      order.save
    end
    x = order.subtotal
    y = order.subtotal
    x + y + a + b + c
  end
end
