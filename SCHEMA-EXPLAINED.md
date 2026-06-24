# Margick Generic Schema — Giải thích chi tiết

> File này giải thích **tư duy thiết kế**, **từng layer**, và **cách các bảng phối hợp với nhau**
> trong `margick-generic-schema.sql`.
> Đọc file này trước khi chỉnh sửa schema.

---

## Mục lục

1. [Vì sao generic?](#1-vì-sao-generic)
2. [Kiến trúc tổng quan — 6 Layer](#2-kiến-trúc-tổng-quan)
3. [Layer 0 · Control Plane](#3-layer-0--control-plane-ctrl_)
4. [Layer 1 · Identity &amp; RBAC (Keycloak)](#4-layer-1--identity--rbac-iam_)
5. [Layer 2 · EAV Metadata](#5-layer-2--eav-metadata-meta_)
6. [Layer 3 · Event Store (CQRS)](#6-layer-3--event-store-es_)
7. [Layer 4 · Commerce Core](#7-layer-4--commerce-core-cc_)
8. [Layer 5 · Projections](#8-layer-5--projections-proj_)
9. [Layer 6 · Builder Link](#9-layer-6--builder-link-bldr_)
10. [Luồng dữ liệu end-to-end](#10-luồng-dữ-liệu-end-to-end)
11. [Keycloak Integration](#11-keycloak-integration)
12. [Quy ước bắt buộc](#12-quy-ước-bắt-buộc)
13. [Thêm ngành mới — checklist](#13-thêm-ngành-mới--checklist)

---

## 1. Vì sao generic?

Schema cũ (`margick-schema.sql`) có bảng hardcode cho từng ngành:

```
cc_retail_products, cc_edu_courses, cc_beauty_services, cc_fnb_ingredients...
```

Thêm ngành mới = thêm 5–10 bảng + sửa `order_items.item_type` + sửa business logic.
Schema mới **đảo ngược logic đó**: ngành chỉ là **config** trong `meta_entity_definitions`.

| Cũ (hardcode)                    | Mới (generic)                                            |
| --------------------------------- | --------------------------------------------------------- |
| `cc_edu_courses` (bảng riêng) | `meta_entities` row với `entity_type = 'edu_course'` |
| Cột`price`, `capacity`...    | `meta_entity_values` row với `field_key = 'price'`   |
| Thêm ngành = ALTER + migration  | Thêm ngành = INSERT vào`meta_entity_definitions`     |

---

## 2. Kiến trúc tổng quan

```
┌─────────────────────────────────────────────────────────────┐
│  margick_control (1 instance)                               │
│  Layer 0: ctrl_*  — tenant registry, billing, provisioning  │
└─────────────────────────────────────────────────────────────┘
                           │ provisions
                           ▼
┌─────────────────────────────────────────────────────────────┐
│  margick_site_<slug> (per-tenant DB)                        │
│                                                             │
│  Layer 1: iam_*    Identity & RBAC  ←── Keycloak sync       │
│  Layer 2: meta_*   EAV Metadata     ←── entity/field config │
│  Layer 3: es_*     Event Store      ←── append-only         │
│  Layer 4: cc_*     Commerce Core    ←── orders/cart/payment  │
│  Layer 5: proj_*   Projections      ←── rebuilt from es_*   │
│  Layer 6: bldr_*   Builder Link     ←── WP ↔ data           │
└─────────────────────────────────────────────────────────────┘
```

**Quan hệ đọc/ghi:**

- App **ghi** vào Layer 3 (events) + Layer 4 (commerce)
- App **đọc** từ Layer 5 (projections) — không query trực tiếp event store
- Layer 2 là **config layer** — ít thay đổi, nhiều đọc

---

## 3. Layer 0 · Control Plane (`ctrl_*`)

**1 instance duy nhất** — không bán hàng, chỉ quản trị hạ tầng.

### Bảng quan trọng

| Bảng                      | Mục đích                                                           |
| -------------------------- | --------------------------------------------------------------------- |
| `ctrl_plans`             | Gói dịch vụ +`limits_json` (giới hạn sản phẩm, user, module) |
| `ctrl_tenants`           | Mỗi site khách hàng = 1 row; lưu`db_dsn` và `keycloak_realm` |
| `ctrl_module_catalog`    | Registry module +`depends_on` + `migrations_uri`                  |
| `ctrl_migrations_ledger` | **Nguồn sự thật**: DB nào đã apply version nào           |

### Cơ chế provisioning

```
ctrl_provisioning_jobs
  → đọc ctrl_template_modules (module nào cần cho template này)
  → tạo per-site DB
  → chạy migration theo thứ tự deps: core → retail → fnb|booking → beauty|edu
  → ghi kết quả vào ctrl_migrations_ledger
```

`ctrl_migrations_ledger` + `schema_hash` trong `ctrl_module_catalog` cho phép phát hiện **schema drift** — khi DDL thực tế khác với version đã ghi.

---

## 4. Layer 1 · Identity & RBAC (`iam_*`)

### Keycloak là nguồn sự thật

- **Keycloak** quản lý authentication, session, token
- Schema chỉ lưu **ánh xạ** và **cache** từ Keycloak

```
Keycloak token (JWT)
  │
  ├── sub (UUID)           → iam_users.keycloak_sub
  ├── email, name          → iam_users.email, full_name
  ├── realm_roles          → sync vào iam_user_roles
  └── custom claims        → sync vào iam_user_attributes
        (preferred_industry, tier, locale, ...)
```

### RBAC model

```
iam_users
  └──(M:N)── iam_user_roles ──── iam_roles
                                    └──(M:N)── iam_role_permissions ──── iam_permissions
                                                                              (resource_type + action)
```

**Permission code format**: `{resource}:{action}`
Ví dụ: `order:create`, `entity:publish`, `payment:refund`, `booking:confirm`

### Fine-grained RBAC

`iam_user_roles` có cột `context_type` + `context_id`:

- `context_type = NULL` → quyền trên toàn site
- `context_type = 'entity_type'` → quyền chỉ trên entity cụ thể

Ví dụ: Staff chỉ manage service của mình: `context_type='beauty_service'`, `context_id=5`

### Handover từ Keycloak attributes

`iam_user_attributes` cho phép Keycloak attribute ảnh hưởng business logic:

```
Keycloak attribute: preferred_industry = "edu"
  → sync vào iam_user_attributes
  → app đọc attribute → hiển thị template edu-first
  → pricing rule có thể check segment qua attribute này
```

---

## 5. Layer 2 · EAV Metadata (`meta_*`)

### Trái tim của generic architecture

Thay vì bảng riêng cho từng ngành, có 3 bảng lõi:

```
meta_entity_definitions     — "Loại" entity (product, course, service...)
meta_field_definitions      — Fields của mỗi loại (title, price, duration...)
meta_entities               — Instance (1 sản phẩm cụ thể, 1 khóa học cụ thể...)
meta_entity_values          — Giá trị field của từng instance (EAV)
```

### Typed EAV — tránh anti-pattern "tất cả là string"

`meta_entity_values` có **nhiều cột typed** thay vì 1 cột `value TEXT`:

```sql
val_string  TEXT          -- title, sku, status
val_int     BIGINT        -- capacity, weight_gram
val_decimal DECIMAL(15,2) -- price, fee
val_bool    TINYINT(1)    -- needs_booking, is_preview
val_json    JSON          -- attributes_json, config
val_ts      TIMESTAMP     -- starts_at, ends_at
```

→ Index được trên từng type; không cần CAST khi query.

### Ví dụ: lưu 1 khóa học

```sql
-- 1. Instance
INSERT INTO meta_entities (entity_type, slug, status) VALUES ('edu_course', 'python-co-ban', 'draft');
-- → id = 42

-- 2. Values
INSERT INTO meta_entity_values (entity_id, field_key, val_string)  VALUES (42, 'title', 'Python cơ bản');
INSERT INTO meta_entity_values (entity_id, field_key, val_decimal) VALUES (42, 'price', 990000);
INSERT INTO meta_entity_values (entity_id, field_key, val_int)     VALUES (42, 'capacity', 30);
INSERT INTO meta_entity_values (entity_id, field_key, val_ts)      VALUES (42, 'starts_at', '2026-08-01 08:00:00');
```

### Category System — đầy đủ EAV

Category cũng được generic hóa hoàn toàn. Có **4 bảng** riêng cho category:

```
meta_category_definitions        — config loại category theo entity_type
meta_category_field_definitions  — field EAV cho category (mỗi ngành khác nhau)
meta_categories                  — instance category (cây hierarchy)
meta_category_values             — giá trị field EAV của từng category
meta_category_visibility         — rule hiển thị theo role/segment
```

#### Hierarchy với materialized path

`meta_categories` dùng cột `path` (materialized path) để query subtree nhanh:

```sql
-- Tạo category gốc: Thời trang (id=1)
INSERT INTO meta_categories (entity_type, name, slug, depth, path)
VALUES ('product', 'Thời trang', 'thoi-trang', 0, '1');

-- Tạo category con: Áo (id=5, parent=1)
INSERT INTO meta_categories (entity_type, name, slug, parent_id, depth, path)
VALUES ('product', 'Áo', 'ao', 1, 1, '1/5');

-- Tạo category cháu: Áo thun (id=12, parent=5)
INSERT INTO meta_categories (entity_type, name, slug, parent_id, depth, path)
VALUES ('product', 'Áo thun', 'ao-thun', 5, 2, '1/5/12');

-- Query toàn bộ cây con của "Thời trang":
SELECT * FROM meta_categories WHERE path LIKE '1/%';
-- → trả về Áo, Áo thun, và mọi cháu chắt khác trong vòng 1 query
```

#### EAV fields cho category — ví dụ từng ngành

| Ngành         | Field key             | Ý nghĩa                    |
| -------------- | --------------------- | ---------------------------- |
| product        | `banner_image`      | Ảnh banner danh mục        |
| product        | `commission_rate`   | Tỉ lệ hoa hồng %          |
| product        | `display_layout`    | grid2/grid3/grid4/list       |
| fnb_item       | `available_from/to` | Khung giờ phục vụ         |
| fnb_item       | `allergen_tags`     | JSON cảnh báo dị ứng     |
| fnb_item       | `is_vegetarian`     | Toggle món chay             |
| beauty_service | `target_gender`     | all/female/male              |
| beauty_service | `target_skin`       | JSON loại da phù hợp      |
| edu_course     | `age_group`         | kids/teen/adult/all          |
| edu_course     | `cert_type`         | Loại chứng chỉ cấp       |
| edu_course     | `skill_tags`        | JSON kỹ năng đạt được |
| edu_exam       | `passing_score`     | Điểm đậu                 |
| edu_exam       | `format`            | online/offline/hybrid        |

#### Lưu field value cho category

```sql
-- Category "Áo thun" (id=12) có banner + layout grid3
INSERT INTO meta_category_values (category_id, field_key, val_string)
VALUES (12, 'display_layout', 'grid3');

INSERT INTO meta_category_values (category_id, field_key, val_int)
VALUES (12, 'commission_rate', 15);
```

#### Visibility rules

```sql
-- Category "VIP Services" chỉ hiện với role customer_vip
INSERT INTO meta_category_visibility (category_id, rule_type, rule_value)
VALUES (99, 'role', 'customer_vip');

-- Category "Dịch vụ theo yêu cầu" chỉ hiện nếu user attribute tier=premium
INSERT INTO meta_category_visibility (category_id, rule_type, rule_value)
VALUES (100, 'attribute', 'tier=premium');
```

#### Thêm field mới cho category mà không cần DDL

```sql
-- Thêm field "min_order_qty" cho category product:
INSERT INTO meta_category_field_definitions
  (entity_type, field_key, display_name, field_type, is_required)
VALUES ('product', 'min_order_qty', 'Số lượng đặt tối thiểu', 'integer', 0);

-- Gán giá trị cho category "Sỉ":
INSERT INTO meta_category_values (category_id, field_key, val_int)
VALUES (200, 'min_order_qty', 10);
```

### Pricing rules

`meta_pricing_rules` cho phép override giá theo context mà không cần sửa entity:

```
Priority cao nhất → thắng:
  base (entity default)
  < tier (theo qty)
  < segment (VIP user)
  < promo (flash sale)
  < bundle (combo deal)
```

### Action definitions

`meta_action_definitions` định nghĩa business action qua metadata:

| Field              | Ý nghĩa                                        |
| ------------------ | ------------------------------------------------ |
| `from_states`    | Trạng thái hợp lệ để kích hoạt action    |
| `to_state`       | Trạng thái sau khi action thành công         |
| `preconditions`  | Điều kiện check trước khi cho phép         |
| `effects_json`   | Side effects: emit event, decrement inventory... |
| `required_perms` | Permissions cần có                             |

---

## 6. Layer 3 · Event Store (`es_*`)

### Nguyên tắc CQRS/Event Sourcing

```
Write path:  App → validate → emit Event → es_events (append-only)
Read path:   es_events → Projection handlers → proj_* → App query
```

**Không bao giờ UPDATE/DELETE row trong `es_events`.**

### Anatomy của 1 event

```json
{
  "event_id": "uuid-v4",
  "event_name": "OrderPlaced",
  "aggregate_type": "order",
  "aggregate_id": "1234",
  "sequence_no": 1,
  "actor_type": "user",
  "actor_id": "42",
  "causation_id": null,
  "correlation_id": "request-uuid",
  "payload": {
    "order_no": "MGK-20260624-001",
    "customer_id": 10,
    "grand_total": 990000,
    "items": [{"entity_type": "edu_course", "entity_id": 42, "qty": 1}]
  },
  "metadata": {
    "tenant_id": 1,
    "ip": "1.2.3.4",
    "source_template": "tutor_001"
  }
}
```

### Idempotency

`UNIQUE KEY uq_event_id (event_id)` — mỗi event chỉ được ghi 1 lần.
Webhook retry / duplicate callback → INSERT IGNORE hoặc check trước.

### Snapshot

`es_snapshots` lưu state tổng hợp tại 1 sequence — tránh replay toàn bộ lịch sử khi rebuild:

```
Rebuild order state:
  1. Lấy snapshot gần nhất (sequence_no = 100)
  2. Replay event từ sequence 101 trở đi
  → Không cần replay từ event #1
```

### Dead Letter Queue

`es_event_dlq` lưu event mà projection handler xử lý thất bại:

- Retry sau
- Alert ops team
- Manual intervention

---

## 7. Layer 4 · Commerce Core (`cc_*`)

### Thin & polymorphic

`cc_orders` và `cc_order_items` **không biết** ngành. Nối với module qua:

```sql
cc_order_items.entity_type  VARCHAR(60)  -- 'edu_course' | 'product' | 'beauty_service'
cc_order_items.entity_id    BIGINT       -- meta_entities.id
```

Không có FK — ràng buộc ở app layer. Index `idx_entity (entity_type, entity_id)` để truy ngược.

### Inventory tổng quát

`cc_inventory` gắn với `meta_entities.id` thay vì `variant_id` hardcode:

- Product variant → entity của type `product_variant`
- FnB item → entity của type `fnb_item`
- Cùng 1 bảng tồn kho cho mọi loại

### Booking tổng quát

`cc_booking_resources` → `cc_booking_slots` → `cc_booking_reservations`
Reservation có `entity_type + entity_id` để biết đặt lịch cho service nào (polymorphic).

---

## 8. Layer 5 · Projections (`proj_*`)

### Read model — không query event store trực tiếp

Mọi query từ UI/API đọc từ `proj_*`:

| Projection                   | Rebuilt từ events                                 |
| ---------------------------- | -------------------------------------------------- |
| `proj_order_state`         | OrderPlaced, PaymentCaptured, OrderCancelled...    |
| `proj_inventory_state`     | InventoryDecremented, InventoryRestocked...        |
| `proj_entity_published`    | EntityPublished, EntityUpdated, EntityArchived...  |
| `proj_slot_availability`   | SlotBooked, SlotCancelled, SlotBlocked...          |
| `proj_student_enrollments` | CourseEnrolled, CourseCompleted, ExamRegistered... |

### Checkpoint tracking

`proj_checkpoints` theo dõi mỗi handler đã xử lý đến event nào:

```
handler: "order_state_projector"  →  last_event_id: 5042
handler: "inventory_projector"    →  last_event_id: 5038
```

→ Sau crash, handler tiếp tục từ `last_event_id + 1`, không replay từ đầu.

### Rebuild

Xóa rows trong `proj_*` + reset `proj_checkpoints` → replay toàn bộ events → state mới.
**Không mất dữ liệu** vì `es_events` là nguồn sự thật.

---

## 9. Layer 6 · Builder Link (`bldr_*`)

Nối WP page/post ↔ data layer — cho phép template không cần viết code PHP:

```
WP page "Danh sách khóa học" (post_id=101)
  └── bldr_bindings row:
        wp_object_type = 'page'
        wp_object_id   = 101
        binding_key    = 'course_grid'
        entity_type    = 'edu_course'
        query_json     = {"status":"published","limit":12,"sort":"price_asc"}
```

Builder plugin đọc binding → query `proj_entity_published` → render template.

---

## 10. Luồng dữ liệu end-to-end

### Luồng: Học viên đăng ký khóa học

```
1. Customer thêm edu_course vào giỏ
   → INSERT cc_cart_items (entity_type='edu_course', entity_id=42)

2. Customer đặt hàng
   → INSERT cc_orders + cc_order_items
   → EMIT event: OrderPlaced (es_events)
   → proj_order_state updated by projector

3. Customer thanh toán
   → INSERT cc_payments
   → EMIT event: PaymentCaptured
   → proj_order_state.payment_status = 'captured'

4. Action: enroll_course (từ meta_action_definitions)
   → precondition check: order.status = 'paid' ✓
   → effect: EMIT event: CourseEnrolled
   → proj_student_enrollments row inserted

5. Student truy cập khóa học
   → App đọc proj_student_enrollments
   → Kiểm tra permission: iam_user_roles → iam_permissions → 'enrollment:read'
```

### Luồng: Thêm ngành mới (ví dụ: Car Rental)

```sql
-- 1. Thêm entity type
INSERT INTO meta_entity_definitions (entity_type, module_key, display_name, is_sellable, is_bookable)
VALUES ('rental_vehicle', 'rental', 'Xe cho thuê', 1, 1);

-- 2. Thêm fields
INSERT INTO meta_field_definitions (entity_type, field_key, display_name, field_type, is_required)
VALUES
  ('rental_vehicle', 'title',       'Tên xe',        'string',  1),
  ('rental_vehicle', 'plate_no',    'Biển số',       'string',  1),
  ('rental_vehicle', 'daily_rate',  'Giá/ngày',      'decimal', 1),
  ('rental_vehicle', 'seats',       'Số chỗ',        'integer', 0);

-- 3. Thêm actions
INSERT INTO meta_action_definitions (action_key, entity_type, display_name, from_states, to_state)
VALUES ('confirm_rental', 'rental_vehicle', 'Xác nhận thuê xe', '["paid"]', 'rented');

-- 4. Thêm permissions
INSERT INTO iam_permissions (code, resource_type, action)
VALUES ('rental_vehicle:create', 'rental_vehicle', 'create');
```

**Không cần tạo bảng mới. Không cần migration DDL.**

---

## 11. Keycloak Integration

### Luồng sync

```
User login → Keycloak phát JWT
  ├── App decode JWT
  ├── Upsert iam_users (keycloak_sub unique key)
  ├── Sync realm_roles → iam_user_roles
  └── Sync custom claims → iam_user_attributes
        (preferred_industry, customer_tier, wp_user_id...)
```

### Custom claims drive business logic

Keycloak Admin → set attribute `customer_tier = "vip"` cho user
→ Sync vào `iam_user_attributes`
→ App check attribute → apply pricing rule với `condition_json = {"user_segment":"vip"}`
→ Giá VIP áp dụng tự động

### Multi-realm (đa tenant)

`ctrl_tenants.keycloak_realm` lưu realm của từng tenant.
Provisioner tạo realm mới khi tạo tenant mới.
`iam_users.keycloak_realm` lưu realm để phân biệt user đa realm trên cùng per-site DB.

---

## 12. Quy ước bắt buộc

| Rule                  | Chi tiết                                                                         |
| --------------------- | --------------------------------------------------------------------------------- |
| **PK**          | `BIGINT UNSIGNED AUTO_INCREMENT` — không dùng UUID làm PK (index bloat)     |
| **Tiền**       | `DECIMAL(15,2)` + cột `currency CHAR(3)`. Tuyệt đối không `FLOAT`      |
| **Enum**        | `VARCHAR` + comment liệt kê giá trị. Không dùng MySQL ENUM (ALTER cứng)  |
| **Timestamps**  | `created_at`, `updated_at`. Soft-delete = `deleted_at TIMESTAMP NULL`       |
| **FK index**    | Mọi cột FK đều có`KEY idx_*` riêng                                        |
| **Polymorphic** | Cặp`entity_type + entity_id` — NO FK, có composite index, ràng buộc ở app |
| **WP refs**     | `wp_user_id`, `wp_media_id`, `content_ref` — NULLABLE, NO FK               |
| **Event store** | Không UPDATE/DELETE`es_events`. Dùng compensating event để undo             |
| **Tiền tệ**   | Lưu amount tại thời điểm transaction (snapshot) — không recalculate        |
| **Projection**  | UI/API chỉ đọc`proj_*`, không query `es_events` trực tiếp               |

---

## 13. Thêm ngành mới — checklist

- [ ] INSERT vào `meta_entity_definitions` (entity_type, module_key, flags)
- [ ] INSERT vào `meta_field_definitions` (fields + types + validation)
- [ ] INSERT vào `meta_action_definitions` (business actions)
- [ ] INSERT vào `iam_permissions` (permissions cho entity mới)
- [ ] INSERT vào `iam_role_permissions` (gán permission cho roles phù hợp)
- [ ] Viết projection handler cho events mới
- [ ] INSERT vào `ctrl_module_catalog` nếu là module riêng
- [ ] Cập nhật `ctrl_template_catalog` / `ctrl_template_modules`

---

## Sơ đồ quan hệ Layer (tóm tắt)

```
ctrl_tenants ──────────────────────────────────────────────────────┐
  (control plane)                                                   │
                                                                    ▼
iam_users ──(sync)── Keycloak                              ctrl_migrations_ledger
  │
  ├── iam_user_roles ── iam_roles ── iam_role_permissions ── iam_permissions
  │
  └── cc_customers
          │
          ├── cc_carts ── cc_cart_items ──(entity_type+id)──► meta_entities
          │                                                          │
          └── cc_orders ── cc_order_items ──(entity_type+id)──► meta_entities
                │                                                    │
                ├── cc_payments ── cc_refunds              meta_entity_values
                │                                          meta_entity_definitions
                └── cc_booking_reservations                meta_field_definitions
                          │                                meta_action_definitions
                          └── cc_booking_slots             meta_pricing_rules
                                    │
                                    └── cc_booking_resources

es_events (append-only) ──► projection handlers ──► proj_*
                                                      ├── proj_order_state
                                                      ├── proj_inventory_state
                                                      ├── proj_entity_published
                                                      ├── proj_slot_availability
                                                      └── proj_student_enrollments

bldr_bindings ──(wp_object_id)──► WP page/post
              ──(entity_type + query_json)──► proj_entity_published
```

---

*margick-generic-schema.sql · 2 databases · ~70 bảng · 6 layers*
*Không hardcode ngành — mọi logic business driven bởi metadata*
