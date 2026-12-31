-- =====================================================================
-- LUMÉRA — Supabase Security & Server-Side Order Validation Script
-- =====================================================================
-- الهدف:
--   1) منع التلاعب بالأسعار أو الإجمالي أو حالة الطلب من جهة المتصفح.
--   2) منع القراءة العامة لبيانات العملاء في جدول orders.
--   3) ضمان عدم تكرار رقم الطلب order_number.
--   4) التحقق من رقم الهاتف والإمارة والكميات وجودة البيانات قبل الحفظ.
--
-- ملاحظة قبل التشغيل:
--   افتح Supabase Dashboard → SQL Editor → New Query ثم الصق هذا السكربت.
--   يفترض السكربت وجود الجدولين public.products و public.orders
--   بالأعمدة المستخدمة في المتجر:
--     products: id, price, is_active (واختيارياً name_ar / name_en / sale_price)
--     orders: order_number, customer_name, customer_phone, emirate,
--             delivery_address, notes, items (jsonb), subtotal,
--             delivery_fee, total, payment_method, status
-- =====================================================================

-- 1) فهرس فريد لمنع تكرار رقم الطلب
CREATE UNIQUE INDEX IF NOT EXISTS orders_order_number_key
  ON public.orders (order_number);

-- 2) تفعيل RLS على الجدولين
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;

-- 3) سياسات جدول products: السماح للزوار بقراءة المنتجات المفعّلة فقط
DROP POLICY IF EXISTS "Public can read active products" ON public.products;
CREATE POLICY "Public can read active products"
  ON public.products
  FOR SELECT
  TO anon, authenticated
  USING (COALESCE(is_active, true) = true);

-- 4) سياسات جدول orders: السماح بالإنشاء فقط ومنع القراءة/التعديل/الحذف العام
--    (يمكنك لاحقاً إدارة الطلبات من لوحة Supabase أو بحساب admin مخصص)
DROP POLICY IF EXISTS "Public can insert orders" ON public.orders;
CREATE POLICY "Public can insert orders"
  ON public.orders
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (
    status = 'new'
    AND payment_method = 'cash_on_delivery'
  );

-- تأكد من حذف أي سياسة قراءة عامة قديمة على جدول orders
DROP POLICY IF EXISTS "Public can read orders" ON public.orders;
DROP POLICY IF EXISTS "Enable read access for all users" ON public.orders;

-- 5) دالة Trigger للتحقق من الطلب وإعادة حساب الأسعار من جدول products
CREATE OR REPLACE FUNCTION public.validate_lumera_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_delivery_fee CONSTANT numeric(10,2) := 20.00;
  v_max_qty      CONSTANT integer       := 4;
  v_allowed_emirates CONSTANT text[] := ARRAY[
    'أبوظبي', 'دبي', 'الشارقة', 'عجمان', 'أم القيوين', 'رأس الخيمة', 'الفجيرة'
  ];
  v_item      jsonb;
  v_item_id   text;
  v_item_qty  integer;
  v_prod_price numeric(10,2);
  v_prod_active boolean;
  v_prod_qty_sum jsonb := '{}'::jsonb;
  v_new_total_qty integer;
  v_subtotal  numeric(10,2) := 0.00;
  v_normalized_items jsonb := '[]'::jsonb;
  v_phone_clean text;
BEGIN
  -- تنظيف وتحقق من البيانات النصية الأساسية
  NEW.order_number     := btrim(COALESCE(NEW.order_number, ''));
  NEW.customer_name    := btrim(COALESCE(NEW.customer_name, ''));
  NEW.customer_phone   := btrim(COALESCE(NEW.customer_phone, ''));
  NEW.emirate          := btrim(COALESCE(NEW.emirate, ''));
  NEW.delivery_address := btrim(COALESCE(NEW.delivery_address, ''));
  NEW.notes            := btrim(COALESCE(NEW.notes, ''));

  IF char_length(NEW.order_number) < 6 THEN
    RAISE EXCEPTION 'Invalid order number';
  END IF;

  IF char_length(NEW.customer_name) < 2 OR char_length(NEW.customer_name) > 100 THEN
    RAISE EXCEPTION 'Invalid customer name';
  END IF;

  v_phone_clean := regexp_replace(NEW.customer_phone, '[\s\-().]', '', 'g');
  IF v_phone_clean !~ '^\+?\d{8,15}$' THEN
    RAISE EXCEPTION 'Invalid phone number';
  END IF;

  IF NOT (NEW.emirate = ANY(v_allowed_emirates)) THEN
    RAISE EXCEPTION 'Invalid emirate';
  END IF;

  IF char_length(NEW.delivery_address) < 10 OR char_length(NEW.delivery_address) > 500 THEN
    RAISE EXCEPTION 'Invalid delivery address';
  END IF;

  -- التحقق من وجود عناصر في الطلب
  IF NEW.items IS NULL OR jsonb_typeof(NEW.items) <> 'array' OR jsonb_array_length(NEW.items) = 0 THEN
    RAISE EXCEPTION 'Order must contain at least one item';
  END IF;

  IF jsonb_array_length(NEW.items) > 20 THEN
    RAISE EXCEPTION 'Too many line items in one order';
  END IF;

  -- إعادة قراءة السعر الحقيقي لكل منتج من جدول products
  FOR v_item IN SELECT value FROM jsonb_array_elements(NEW.items) LOOP
    v_item_id := btrim(COALESCE(v_item->>'id', ''));
    IF v_item_id = '' THEN
      RAISE EXCEPTION 'Missing product id in order item';
    END IF;

    BEGIN
      v_item_qty := (v_item->>'qty')::integer;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Invalid item quantity';
    END;

    IF v_item_qty < 1 OR v_item_qty > v_max_qty THEN
      RAISE EXCEPTION 'Item quantity out of allowed range (1-%).', v_max_qty;
    END IF;

    -- فرض سقف 4 قطع لنفس المنتج حتى لو قُسّم على مقاسات مختلفة
    v_new_total_qty := COALESCE((v_prod_qty_sum->>v_item_id)::integer, 0) + v_item_qty;
    IF v_new_total_qty > v_max_qty THEN
      RAISE EXCEPTION 'Total quantity per product cannot exceed %.', v_max_qty;
    END IF;
    v_prod_qty_sum := jsonb_set(v_prod_qty_sum, ARRAY[v_item_id], to_jsonb(v_new_total_qty));

    -- جلب السعر الحقيقي وحالة المنتج (مقارنة id كـ text لتوافق uuid/bigint/int)
    SELECT p.price::numeric(10,2), COALESCE(p.is_active, true)
      INTO v_prod_price, v_prod_active
      FROM public.products p
     WHERE p.id::text = v_item_id
     LIMIT 1;

    IF NOT FOUND OR NOT v_prod_active THEN
      RAISE EXCEPTION 'Product % is unavailable.', v_item_id;
    END IF;

    IF v_prod_price IS NULL OR v_prod_price < 0 THEN
      RAISE EXCEPTION 'Product % has invalid price.', v_item_id;
    END IF;

    v_subtotal := v_subtotal + (v_prod_price * v_item_qty);

    v_normalized_items := v_normalized_items || jsonb_build_array(
      jsonb_build_object(
        'id',    v_item_id,
        'name',  left(btrim(COALESCE(v_item->>'name', '')), 180),
        'size',  NULLIF(btrim(COALESCE(v_item->>'size', '')), ''),
        'qty',   v_item_qty,
        'price', v_prod_price
      )
    );
  END LOOP;

  -- فرض القيم المحسوبة من السيرفر دائماً (تجاهل أي قيم مزوّرة من المتصفح)
  NEW.items          := v_normalized_items;
  NEW.subtotal       := v_subtotal;
  NEW.delivery_fee   := v_delivery_fee;
  NEW.total          := v_subtotal + v_delivery_fee;
  NEW.payment_method := 'cash_on_delivery';
  NEW.status         := 'new';

  RETURN NEW;
END;
$$;

-- 6) ربط الـ Trigger بجدول orders قبل كل INSERT
DROP TRIGGER IF EXISTS trg_validate_lumera_order ON public.orders;
CREATE TRIGGER trg_validate_lumera_order
  BEFORE INSERT ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.validate_lumera_order();

-- 7) (اختياري) إذا كان لديك عمود requires_size تريد إضافته مستقبلاً:
--    لتحديد ما إذا كان كل منتج يحتاج مقاس عباية أم لا بدقة 100%:
-- ALTER TABLE public.products
--   ADD COLUMN IF NOT EXISTS requires_size boolean;
--
-- بعدها يمكنك ضبط false للإكسسوارات و true للعبايات في جدول products،
-- والمتجر المحدّث سيحترم هذا العمود تلقائياً إذا وُجد!
