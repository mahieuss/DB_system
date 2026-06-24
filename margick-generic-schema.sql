-- =====================================================================
-- MARGICK COMMERCE — GENERIC DATABASE SCHEMA
-- Kiến trúc: EAV Metadata · Keycloak RBAC · Event Sourcing / CQRS
-- Engine : InnoDB · utf8mb4 · MySQL 8.0.16+ / MariaDB 10.4+
--
-- 6 LAYER:
--   Layer 0 · ctrl_*     — Control Plane  : tenant registry, billing, provisioning
--   Layer 1 · iam_*      — Identity/RBAC  : Keycloak bridge, roles, permissions
--   Layer 2 · meta_*     — EAV Metadata   : entity/field/action definitions
--   Layer 3 · es_*       — Event Store    : append-only, source of truth
--   Layer 4 · cc_*       — Commerce Core  : orders, cart, payments (thin + polymorphic)
--   Layer 5 · proj_*     — Projections    : read models tính từ event stream
--   Layer 6 · bldr_*     — Builder Link   : WP ↔ data bindings
--
-- QUY ƯỚC:
--   PK       : BIGINT UNSIGNED AUTO_INCREMENT
--   Tiền     : DECIMAL(15,2) + cột currency
--   Enum     : VARCHAR + comment liệt kê giá trị hợp lệ
--   JSON     : snapshot / config / metadata
--   FK refs  : có index; polymorphic refs (entity_type+entity_id) = NO FK
--   WP refs  : wp_* NULLABLE, NO FK (schema độc lập với WordPress)
--   Thời gian: created_at, updated_at; soft-delete = deleted_at
-- =====================================================================

SET NAMES utf8mb4;
SET FOREIGN_KEY_CHECKS = 0;


-- #####################################################################
-- LAYER 0 · CONTROL PLANE  (margick_control)
-- Một instance trung tâm. Không bán hàng — chỉ quản trị tenant & hạ tầng.
-- #####################################################################

CREATE DATABASE IF NOT EXISTS margick_control
  DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE margick_control;

-- Gói dịch vụ
CREATE TABLE ctrl_plans (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  code            VARCHAR(40)   NOT NULL,
  name            VARCHAR(120)  NOT NULL,
  price_monthly   DECIMAL(15,2) NOT NULL DEFAULT 0,
  currency        CHAR(3)       NOT NULL DEFAULT 'S$',
  limits_json     JSON          NULL,   -- {"max_products":500,"max_users":10,"modules":["retail","fnb"]}
  features_json   JSON          NULL,   -- feature flags theo gói
  active          TINYINT(1)    NOT NULL DEFAULT 1,
  created_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_code (code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Gói dịch vụ & giới hạn tài nguyên';

-- Registry module + version + nguồn migration
CREATE TABLE ctrl_module_catalog (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  module_key       VARCHAR(40)  NOT NULL,   -- core|retail|fnb|beauty|edu|booking
  title            VARCHAR(120) NOT NULL,
  category         VARCHAR(32)  NOT NULL,   -- core|industry|extension|crosscut
  latest_version   VARCHAR(20)  NOT NULL,
  depends_on       JSON         NULL,       -- ["core"] / ["core","retail"]
  migrations_uri   VARCHAR(255) NOT NULL,
  schema_hash      VARCHAR(64)  NULL,       -- SHA-256 của DDL hiện tại (phát hiện drift)
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_module (module_key)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Registry module và phụ thuộc';

-- Catalog template
CREATE TABLE ctrl_template_catalog (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  template_code   VARCHAR(80)  NOT NULL,
  title           VARCHAR(191) NOT NULL,
  industry        VARCHAR(32)  NOT NULL,   -- retail|fnb|beauty|edu|generic
  version         VARCHAR(20)  NOT NULL DEFAULT '1.0.0',
  status          VARCHAR(32)  NOT NULL DEFAULT 'draft',   -- draft|published|deprecated
  manifest_json   JSON         NOT NULL,   -- required_modules, pages, bindings, sample_data
  asset_uri       VARCHAR(255) NULL,
  thumbnail_uri   VARCHAR(255) NULL,
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  deleted_at      TIMESTAMP    NULL,
  UNIQUE KEY uq_code_ver (template_code, version),
  KEY idx_industry_status (industry, status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='1000–2000 template config';

-- M:N template ↔ module
CREATE TABLE ctrl_template_modules (
  template_id BIGINT UNSIGNED NOT NULL,
  module_key  VARCHAR(40)    NOT NULL,
  min_version VARCHAR(20)    NULL,
  PRIMARY KEY (template_id, module_key),
  KEY idx_module (module_key),
  CONSTRAINT fk_tm_template FOREIGN KEY (template_id) REFERENCES ctrl_template_catalog(id),
  CONSTRAINT fk_tm_module   FOREIGN KEY (module_key)  REFERENCES ctrl_module_catalog(module_key)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Tenant (site khách hàng)
CREATE TABLE ctrl_tenants (
  id                BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  name              VARCHAR(191) NOT NULL,
  slug              VARCHAR(120) NOT NULL,
  db_dsn            VARCHAR(255) NOT NULL,   -- connection string tới per-site DB
  keycloak_realm    VARCHAR(120) NULL,       -- realm Keycloak của tenant này
  industry_main     VARCHAR(32)  NULL,
  plan_id           BIGINT UNSIGNED NULL,
  status            VARCHAR(32)  NOT NULL DEFAULT 'provisioning',
  -- provisioning|active|suspended|deleted
  metadata_json     JSON         NULL,       -- custom config tenant
  created_at        TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at        TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_slug (slug),
  KEY idx_status (status),
  KEY idx_plan (plan_id),
  CONSTRAINT fk_tenant_plan FOREIGN KEY (plan_id) REFERENCES ctrl_plans(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Registry tenant + Keycloak realm mapping';

-- Subscription billing
CREATE TABLE ctrl_subscriptions (
  id                  BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  tenant_id           BIGINT UNSIGNED NOT NULL,
  plan_id             BIGINT UNSIGNED NOT NULL,
  status              VARCHAR(20) NOT NULL DEFAULT 'active',   -- active|past_due|cancelled
  started_at          TIMESTAMP   NULL,
  current_period_end  TIMESTAMP   NULL,
  cancelled_at        TIMESTAMP   NULL,
  created_at          TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_tenant (tenant_id),
  KEY idx_plan (plan_id),
  CONSTRAINT fk_sub_tenant FOREIGN KEY (tenant_id) REFERENCES ctrl_tenants(id),
  CONSTRAINT fk_sub_plan   FOREIGN KEY (plan_id)   REFERENCES ctrl_plans(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Hàng đợi provisioning
CREATE TABLE ctrl_provisioning_jobs (
  id            BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  tenant_id     BIGINT UNSIGNED NOT NULL,
  template_code VARCHAR(80) NOT NULL,
  status        VARCHAR(32) NOT NULL DEFAULT 'queued',   -- queued|running|done|failed
  steps_json    JSON        NULL,
  error         TEXT        NULL,
  created_at    TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at    TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_tenant (tenant_id),
  KEY idx_status (status),
  CONSTRAINT fk_job_tenant FOREIGN KEY (tenant_id) REFERENCES ctrl_tenants(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Ledger migration — nguồn sự thật: DB nào đã apply version nào
CREATE TABLE ctrl_migrations_ledger (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  tenant_id   BIGINT UNSIGNED NOT NULL,
  module_key  VARCHAR(40) NOT NULL,
  version     VARCHAR(20) NOT NULL,
  status      VARCHAR(32) NOT NULL DEFAULT 'applied',   -- applied|failed|rolled_back
  checksum    VARCHAR(64) NULL,
  applied_at  TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_tenant_module_ver (tenant_id, module_key, version),
  KEY idx_tenant_module (tenant_id, module_key),
  CONSTRAINT fk_ledger_tenant FOREIGN KEY (tenant_id) REFERENCES ctrl_tenants(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Chìa khóa scale N DB an toàn';

-- Seed module catalog
INSERT INTO ctrl_module_catalog (module_key, title, category, latest_version, depends_on, migrations_uri) VALUES
  ('core',    'Commerce Core', 'core',      '1.0.0', JSON_ARRAY(),                  'modules/core/migrations'),
  ('retail',  'Retail',        'industry',  '1.0.0', JSON_ARRAY('core'),            'modules/retail/migrations'),
  ('fnb',     'F&B Extension', 'extension', '1.0.0', JSON_ARRAY('core','retail'),   'modules/fnb/migrations'),
  ('beauty',  'Beauty',        'industry',  '1.0.0', JSON_ARRAY('core','booking'),  'modules/beauty/migrations'),
  ('edu',     'Education',     'industry',  '1.0.0', JSON_ARRAY('core','booking'),  'modules/edu/migrations'),
  ('booking', 'Booking',       'crosscut',  '1.0.0', JSON_ARRAY('core'),            'modules/booking/migrations');


-- #####################################################################
-- LAYER 1 · IDENTITY / RBAC  (per-site DB: iam_*)
-- Keycloak là nguồn sự thật về identity.
-- Schema chỉ lưu: mapping user, roles, permissions, synced attributes.
-- #####################################################################

CREATE DATABASE IF NOT EXISTS margick_site_template
  DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE margick_site_template;

-- User local — ánh xạ Keycloak subject → per-site identity
CREATE TABLE iam_users (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  keycloak_sub     VARCHAR(64)  NOT NULL,   -- Keycloak subject UUID
  keycloak_realm   VARCHAR(120) NULL,       -- realm (đa realm nếu cần)
  email            VARCHAR(191) NULL,
  full_name        VARCHAR(191) NULL,
  wp_user_id       BIGINT UNSIGNED NULL,    -- ref WP user (no FK)
  status           VARCHAR(20)  NOT NULL DEFAULT 'active',   -- active|blocked|deleted
  last_token_at    TIMESTAMP    NULL,        -- lần cuối sync token
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_kc_sub (keycloak_sub),
  KEY idx_email (email),
  KEY idx_wp (wp_user_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Bridge Keycloak ↔ per-site identity';

-- Attributes sync từ Keycloak token claims
CREATE TABLE iam_user_attributes (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  user_id      BIGINT UNSIGNED NOT NULL,
  attr_key     VARCHAR(80)  NOT NULL,   -- ví dụ: preferred_industry, tier, locale
  attr_value   TEXT         NULL,
  source       VARCHAR(20)  NOT NULL DEFAULT 'keycloak',   -- keycloak|manual
  synced_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_user_attr (user_id, attr_key),
  KEY idx_user (user_id),
  CONSTRAINT fk_uattr_user FOREIGN KEY (user_id) REFERENCES iam_users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Keycloak token claims → local attr store';

-- Định nghĩa role
CREATE TABLE iam_roles (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  code        VARCHAR(60)  NOT NULL,   -- admin|manager|staff|customer|guest
  name        VARCHAR(120) NOT NULL,
  scope       VARCHAR(20)  NOT NULL DEFAULT 'tenant',   -- tenant|global
  description TEXT         NULL,
  created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_code (code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- User → Role (M:N; context = entity_type+entity_id cho phân quyền fine-grained)
CREATE TABLE iam_user_roles (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  user_id         BIGINT UNSIGNED NOT NULL,
  role_id         BIGINT UNSIGNED NOT NULL,
  context_type    VARCHAR(40)  NULL,   -- NULL = toàn site; 'entity_type' = gắn entity cụ thể
  context_id      BIGINT UNSIGNED NULL,
  granted_by      BIGINT UNSIGNED NULL,   -- user_id người cấp
  expires_at      TIMESTAMP NULL,
  created_at      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_user (user_id),
  KEY idx_role (role_id),
  KEY idx_context (context_type, context_id),
  CONSTRAINT fk_ur_user FOREIGN KEY (user_id) REFERENCES iam_users(id) ON DELETE CASCADE,
  CONSTRAINT fk_ur_role FOREIGN KEY (role_id) REFERENCES iam_roles(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Định nghĩa permission (resource_type + action)
CREATE TABLE iam_permissions (
  id            BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  code          VARCHAR(100) NOT NULL,   -- entity:product:create | order:read | booking:confirm
  resource_type VARCHAR(60)  NOT NULL,   -- entity_type key hoặc 'order','cart','payment'...
  action        VARCHAR(40)  NOT NULL,   -- create|read|update|delete|publish|confirm|cancel|refund
  description   TEXT         NULL,
  UNIQUE KEY uq_code (code),
  KEY idx_resource (resource_type, action)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Role → Permission (M:N)
CREATE TABLE iam_role_permissions (
  role_id       BIGINT UNSIGNED NOT NULL,
  permission_id BIGINT UNSIGNED NOT NULL,
  PRIMARY KEY (role_id, permission_id),
  KEY idx_permission (permission_id),
  CONSTRAINT fk_rp_role FOREIGN KEY (role_id)       REFERENCES iam_roles(id)       ON DELETE CASCADE,
  CONSTRAINT fk_rp_perm FOREIGN KEY (permission_id) REFERENCES iam_permissions(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Audit log phân quyền (ai cấp/thu quyền gì, khi nào)
CREATE TABLE iam_permission_audit (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  actor_id    BIGINT UNSIGNED NULL,   -- iam_users.id
  action      VARCHAR(20)  NOT NULL,   -- grant|revoke
  target_type VARCHAR(20)  NOT NULL,   -- user_role|role_permission
  target_id   BIGINT UNSIGNED NOT NULL,
  reason      VARCHAR(255) NULL,
  created_at  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_actor (actor_id),
  KEY idx_target (target_type, target_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;


-- #####################################################################
-- LAYER 2 · EAV METADATA  (meta_*)
-- TỔNG QUÁT HÓA HOÀN TOÀN: mọi "loại thực thể" (product, course, service, booking_resource...)
-- đều là config trong layer này — không hardcode bảng ngành.
--
-- PROCESS GENERALIZATION:
--   1. Entity Definition (meta_entity_definitions)
--   2. Field Schema (meta_field_definitions + meta_field_constraints)
--   3. Category System (per entity_type)
--   4. Visibility Rules (role/segment/attribute-based)
--   5. Action State Machine (meta_action_definitions + meta_action_transitions)
--   6. Business Logic (pricing, validation, compute) — all driven by metadata
--
-- KEYCLOAK INTEGRATION:
--   - iam_users <-> keycloak_sub (identity bridge)
--   - meta_field_definitions can reference keycloak attributes (attr_key_ref)
--   - Visibility rules can filter by Keycloak claims (role, tier, preferred_industry)
-- #####################################################################

-- Định nghĩa loại entity (thay thế cc_retail_products / cc_edu_courses / ...)
CREATE TABLE meta_entity_definitions (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type      VARCHAR(60)  NOT NULL,   -- product|course|service|booking_resource|exam|instructor
  module_key       VARCHAR(40)  NOT NULL,   -- core|retail|edu|beauty|booking
  display_name     VARCHAR(120) NOT NULL,
  icon             VARCHAR(80)  NULL,
  is_sellable      TINYINT(1)   NOT NULL DEFAULT 1,   -- có thể bán qua cart/order không
  is_bookable      TINYINT(1)   NOT NULL DEFAULT 0,   -- cần slot/booking không
  has_variants     TINYINT(1)   NOT NULL DEFAULT 0,   -- có variant (size/màu) không
  has_inventory    TINYINT(1)   NOT NULL DEFAULT 0,   -- cần quản lý tồn kho không
  has_recipe       TINYINT(1)   NOT NULL DEFAULT 0,   -- có công thức nguyên liệu không
  config_json      JSON         NULL,   -- cấu hình mở rộng tuỳ entity_type
  status           VARCHAR(20)  NOT NULL DEFAULT 'active',
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_entity_type (entity_type),
  KEY idx_module (module_key)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Registry loại thực thể — thay thế bảng hardcode từng ngành';

-- Định nghĩa field/attribute cho từng entity_type — TỔNG QUÁT HÓA
CREATE TABLE meta_field_definitions (
  id                  BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type         VARCHAR(60)  NOT NULL,   -- FK logic tới meta_entity_definitions.entity_type
  field_key           VARCHAR(80)  NOT NULL,   -- title|price|duration_min|sku|capacity...
  display_name        VARCHAR(120) NOT NULL,
  field_type          VARCHAR(20)  NOT NULL,   -- string|text|integer|decimal|boolean|json|timestamp|media_ref|entity_ref|keycloak_attr
  is_required         TINYINT(1)   NOT NULL DEFAULT 0,
  is_searchable       TINYINT(1)   NOT NULL DEFAULT 0,   -- có index full-text không
  is_filterable       TINYINT(1)   NOT NULL DEFAULT 0,
  is_sortable         TINYINT(1)   NOT NULL DEFAULT 0,
  is_visibility_rule  TINYINT(1)   NOT NULL DEFAULT 0,   -- field này dùng để filter visibility (segment, role, tier)
  default_value       TEXT         NULL,
  keycloak_attr_ref   VARCHAR(80)  NULL,      -- nếu field_type='keycloak_attr', tên attribute trong token (preferred_industry, tier...)
  validation_json     JSON         NULL,   -- {"min":0,"max":9999,"pattern":"...","allowed_values":[...]}
  compute_expr        TEXT         NULL,      -- nếu field là computed: SQL expression để tính (vd: "base_price * quantity")
  ui_widget           VARCHAR(40)  NULL,   -- text|textarea|select|toggle|datepicker|mediaupload|keycloak_select
  options_json        JSON         NULL,   -- cho select: [{"value":"draft","label":"Nháp"}]
  position            INT          NOT NULL DEFAULT 0,
  group_name          VARCHAR(60)  NULL,   -- nhóm hiển thị trên form (General|Pricing|Media|Keycloak)
  created_at          TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at          TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_entity_field (entity_type, field_key),
  KEY idx_entity_type (entity_type),
  KEY idx_keycloak_ref (keycloak_attr_ref)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Định nghĩa field tổng quát — support computed fields, Keycloak attributes, visibility';

-- ── CATEGORY SYSTEM ─────────────────────────────────────────────────
-- Đầy đủ EAV cho category: definitions → fields → instances → values
-- Mỗi entity_type có field riêng cho category của mình.
-- ────────────────────────────────────────────────────────────────────

-- Định nghĩa loại category (mỗi entity_type có config category riêng)
CREATE TABLE meta_category_definitions (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type      VARCHAR(60)  NOT NULL,   -- category này dùng cho entity_type nào
  display_name     VARCHAR(120) NOT NULL,   -- vd: "Danh mục sản phẩm", "Chủ đề khóa học"
  allow_multiple   TINYINT(1)   NOT NULL DEFAULT 1,   -- entity có thể thuộc nhiều category không
  max_depth        INT          NOT NULL DEFAULT 3,    -- chiều sâu tối đa của hierarchy
  display_mode     VARCHAR(20)  NOT NULL DEFAULT 'tree',  -- tree|flat|grid
  icon_set         VARCHAR(40)  NULL,    -- bộ icon dùng cho category này
  config_json      JSON         NULL,   -- cấu hình mở rộng tuỳ ngành
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_entity_type (entity_type)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Config loại category theo entity_type';

-- Field definitions cho category (EAV — mỗi ngành thêm field riêng)
CREATE TABLE meta_category_field_definitions (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type     VARCHAR(60)  NOT NULL,   -- gắn với meta_category_definitions.entity_type
  field_key       VARCHAR(80)  NOT NULL,   -- banner_image|commission_rate|age_group|difficulty...
  display_name    VARCHAR(120) NOT NULL,
  field_type      VARCHAR(20)  NOT NULL,   -- string|text|integer|decimal|boolean|json|timestamp|media_ref
  is_required     TINYINT(1)   NOT NULL DEFAULT 0,
  default_value   TEXT         NULL,
  validation_json JSON         NULL,
  ui_widget       VARCHAR(40)  NULL,
  position        INT          NOT NULL DEFAULT 0,
  group_name      VARCHAR(60)  NULL,       -- General|Display|SEO|Rules
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_entity_field (entity_type, field_key),
  KEY idx_entity_type (entity_type)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Field definitions cho category — EAV tầng category';

-- Category instance (node trong cây hierarchy)
CREATE TABLE meta_categories (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type  VARCHAR(60)  NOT NULL,   -- gắn với meta_category_definitions.entity_type
  parent_id    BIGINT UNSIGNED NULL,
  name         VARCHAR(191) NOT NULL,
  slug         VARCHAR(191) NOT NULL,
  description  TEXT         NULL,
  icon         VARCHAR(80)  NULL,        -- icon class hoặc media ref
  image_url    VARCHAR(512) NULL,        -- ảnh đại diện category
  position     INT          NOT NULL DEFAULT 0,
  depth        INT          NOT NULL DEFAULT 0,   -- 0 = root
  path         VARCHAR(512) NULL,        -- materialized path: "1/5/12" để query subtree nhanh
  is_featured  TINYINT(1)   NOT NULL DEFAULT 0,
  status       VARCHAR(20)  NOT NULL DEFAULT 'active',   -- active|hidden|archived
  seo_title    VARCHAR(191) NULL,
  seo_desc     VARCHAR(320) NULL,
  created_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  deleted_at   TIMESTAMP    NULL,
  KEY idx_entity_parent (entity_type, parent_id),
  KEY idx_slug          (entity_type, slug),
  KEY idx_path          (entity_type, path(100)),
  KEY idx_featured      (entity_type, is_featured, status),
  CONSTRAINT fk_cat_parent FOREIGN KEY (parent_id) REFERENCES meta_categories(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Category instance — hỗ trợ hierarchy + materialized path';

-- EAV values cho category (ngành nào thêm field gì, lưu ở đây)
CREATE TABLE meta_category_values (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  category_id  BIGINT UNSIGNED NOT NULL,
  field_key    VARCHAR(80)  NOT NULL,   -- tham chiếu meta_category_field_definitions.field_key
  val_string   TEXT         NULL,
  val_int      BIGINT       NULL,
  val_decimal  DECIMAL(15,2) NULL,
  val_bool     TINYINT(1)   NULL,
  val_json     JSON         NULL,
  val_ts       TIMESTAMP    NULL,
  created_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_cat_field (category_id, field_key),
  KEY idx_category (category_id),
  KEY idx_field_string  (field_key, val_string(40)),
  KEY idx_field_decimal (field_key, val_decimal),
  CONSTRAINT fk_cv_category FOREIGN KEY (category_id) REFERENCES meta_categories(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='EAV values cho category — typed columns';

-- Visibility rules: category hiện với segment/role nào
CREATE TABLE meta_category_visibility (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  category_id  BIGINT UNSIGNED NOT NULL,
  rule_type    VARCHAR(20) NOT NULL,   -- role|segment|attribute|always
  rule_value   VARCHAR(120) NULL,      -- role code / segment name / attribute key=value
  KEY idx_category (category_id),
  CONSTRAINT fk_cv_cat FOREIGN KEY (category_id) REFERENCES meta_categories(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Điều kiện hiển thị category theo role/segment';

-- Tag tổng quát
CREATE TABLE meta_tags (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type VARCHAR(60)  NOT NULL,
  name        VARCHAR(120) NOT NULL,
  slug        VARCHAR(120) NOT NULL,
  color       VARCHAR(20)  NULL,
  UNIQUE KEY uq_entity_tag (entity_type, slug)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Bảng INSTANCE entity (1 row = 1 sản phẩm / 1 khóa học / 1 dịch vụ...)
CREATE TABLE meta_entities (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type     VARCHAR(60)  NOT NULL,   -- trỏ tới meta_entity_definitions.entity_type
  slug            VARCHAR(191) NULL,
  status          VARCHAR(20)  NOT NULL DEFAULT 'draft',   -- draft|published|archived|deleted
  owner_user_id   BIGINT UNSIGNED NULL,   -- iam_users.id (instructor, staff...)
  parent_id       BIGINT UNSIGNED NULL,   -- variant/child entity
  sort_order      INT          NOT NULL DEFAULT 0,
  published_at    TIMESTAMP    NULL,
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  deleted_at      TIMESTAMP    NULL,
  KEY idx_entity_type (entity_type),
  KEY idx_status (entity_type, status),
  KEY idx_owner (owner_user_id),
  KEY idx_parent (parent_id),
  KEY idx_slug (slug)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Instance của mọi entity (product, course, service...) — EAV root';

-- Values của field (EAV value table) — typed columns
CREATE TABLE meta_entity_values (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_id   BIGINT UNSIGNED NOT NULL,
  field_key   VARCHAR(80)  NOT NULL,   -- tham chiếu meta_field_definitions.field_key
  -- Mỗi type dùng cột riêng; các cột khác NULL
  val_string  TEXT         NULL,
  val_int     BIGINT       NULL,
  val_decimal DECIMAL(15,2) NULL,
  val_bool    TINYINT(1)   NULL,
  val_json    JSON         NULL,
  val_ts      TIMESTAMP    NULL,
  created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_entity_field (entity_id, field_key),
  KEY idx_entity (entity_id),
  KEY idx_field_string (field_key, val_string(40)),   -- filter/search thông dụng
  KEY idx_field_int    (field_key, val_int),
  KEY idx_field_decimal(field_key, val_decimal),
  CONSTRAINT fk_ev_entity FOREIGN KEY (entity_id) REFERENCES meta_entities(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='EAV value store — typed columns tránh cast toàn bộ là string';

-- M:N entity ↔ category
CREATE TABLE meta_entity_categories (
  entity_id   BIGINT UNSIGNED NOT NULL,
  category_id BIGINT UNSIGNED NOT NULL,
  PRIMARY KEY (entity_id, category_id),
  KEY idx_category (category_id),
  CONSTRAINT fk_ec_entity   FOREIGN KEY (entity_id)   REFERENCES meta_entities(id)    ON DELETE CASCADE,
  CONSTRAINT fk_ec_category FOREIGN KEY (category_id) REFERENCES meta_categories(id)  ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- M:N entity ↔ tag
CREATE TABLE meta_entity_tags (
  entity_id BIGINT UNSIGNED NOT NULL,
  tag_id    BIGINT UNSIGNED NOT NULL,
  PRIMARY KEY (entity_id, tag_id),
  KEY idx_tag (tag_id),
  CONSTRAINT fk_et_entity FOREIGN KEY (entity_id) REFERENCES meta_entities(id) ON DELETE CASCADE,
  CONSTRAINT fk_et_tag    FOREIGN KEY (tag_id)    REFERENCES meta_tags(id)     ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Media gắn vào entity (ảnh, video, tài liệu)
CREATE TABLE meta_entity_media (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_id    BIGINT UNSIGNED NOT NULL,
  media_role   VARCHAR(40)  NOT NULL DEFAULT 'gallery',   -- thumbnail|gallery|document|video
  wp_media_id  BIGINT UNSIGNED NULL,   -- ref WP attachment (no FK)
  url          VARCHAR(512) NULL,      -- fallback nếu không dùng WP media
  alt_text     VARCHAR(255) NULL,
  position     INT          NOT NULL DEFAULT 0,
  KEY idx_entity (entity_id),
  CONSTRAINT fk_em_entity FOREIGN KEY (entity_id) REFERENCES meta_entities(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Định nghĩa action business (place_order / confirm_booking / enroll / refund...) — TỔNG QUÁT
-- State machine tổng quát cho tất cả entity_type
CREATE TABLE meta_action_definitions (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  action_key       VARCHAR(80)  NOT NULL,   -- place_order|confirm_booking|enroll_course|refund|publish|archive
  entity_type      VARCHAR(60)  NULL,       -- NULL = global action (publish, archive)
  display_name     VARCHAR(120) NOT NULL,
  description      TEXT         NULL,
  from_states      JSON         NOT NULL,   -- ["pending","processing"] — trạng thái cho phép kích hoạt
  to_state         VARCHAR(40)  NOT NULL,   -- trạng thái sau khi action chạy thành công
  preconditions    JSON         NULL,       -- state machine conditions: {"min_qty":1,"requires_payment":true,"segment_eq":"vip"}
  -- Keycloak-aware conditions: {"user_tier_in":["premium","enterprise"],"required_attrs":["approval_manager"]}
  side_effects     JSON         NULL,       -- side effects: emit events, decrement inventory, send notification
  required_perms   JSON         NOT NULL,   -- ["order:create","inventory:decrement"] — must intersect user perms
  is_reversible    TINYINT(1)   NOT NULL DEFAULT 0,   -- có thể undo/rollback không
  rollback_action  VARCHAR(80)  NULL,       -- action_key để undo (vd: cancel_order)
  audit_enabled    TINYINT(1)   NOT NULL DEFAULT 1,   -- ghi lại vào audit log
  segment_rules    JSON         NULL,       -- segment-based rules: {"vip":{"to_state":"priority"},"regular":{...}}
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_action (action_key, entity_type),
  KEY idx_entity_type (entity_type)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='State machine tổng quát — driven bởi metadata, Keycloak-aware, segment-aware';

-- Pricing rule tổng quát (thay thế price hardcode trên từng entity) — KEYCLOAK + SEGMENT AWARE
CREATE TABLE meta_pricing_rules (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_type      VARCHAR(60)  NULL,       -- NULL = áp cho tất cả entity_type
  entity_id        BIGINT UNSIGNED NULL,    -- NULL = áp theo entity_type; specific = override
  rule_type        VARCHAR(30)  NOT NULL,   -- base|tier|segment|keycloak_attr|promo|bundle|volume
  name             VARCHAR(120) NOT NULL,
  price            DECIMAL(15,2) NULL,
  currency         CHAR(3)      NOT NULL DEFAULT 'VND',
  -- Condition tổng quát:
  -- Segment-based: {"segment":"vip"}
  -- Keycloak-based: {"keycloak_attr":"tier","attr_value":"premium"}
  -- Quantity-based: {"min_qty":3,"max_qty":10}
  -- Time-based: {"weekday":"mon,tue,wed"}
  condition_json   JSON         NULL,
  discount_type    VARCHAR(20)  NULL,      -- percent|fixed|tiered
  discount_value   DECIMAL(15,2) NULL,
  priority         INT          NOT NULL DEFAULT 0,   -- cao = apply trước
  starts_at        TIMESTAMP    NULL,
  ends_at          TIMESTAMP    NULL,
  active           TINYINT(1)   NOT NULL DEFAULT 1,
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_entity (entity_type, entity_id),
  KEY idx_active (active, starts_at, ends_at),
  KEY idx_priority (priority, active)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Pricing rule tổng quát — Keycloak tier / segment / volume aware';

-- ── PROCESS GENERALIZATION: Field Constraints ──────────────────────────
-- Tổng quát hóa validation rules thành constraints (thay vì hardcode trong code)
CREATE TABLE meta_field_constraints (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  field_id        BIGINT UNSIGNED NOT NULL,   -- ref meta_field_definitions.id
  constraint_type VARCHAR(40)  NOT NULL,   -- required|unique|min_length|max_length|pattern|min_value|max_value|enum|custom
  constraint_expr TEXT         NOT NULL,   -- vd: "^[a-z0-9-]+$" cho regex; "0" = min; "100" = max
  error_message   VARCHAR(255) NOT NULL,   -- hiển thị khi validation fail
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_field_constraint (field_id, constraint_type),
  KEY idx_field (field_id),
  CONSTRAINT fk_fc_field FOREIGN KEY (field_id) REFERENCES meta_field_definitions(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Validation constraints tổng quát';

-- ── PROCESS GENERALIZATION: Action Transitions ──────────────────────────
-- State machine transitions tổng quát (hỗ trợ complex workflows)
CREATE TABLE meta_action_transitions (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  action_id       BIGINT UNSIGNED NOT NULL,   -- ref meta_action_definitions.id
  from_state      VARCHAR(40)  NOT NULL,
  to_state        VARCHAR(40)  NOT NULL,
  condition_json  JSON         NULL,   -- guard conditions: {"requires_payment":true,"min_items":1}
  effects_json    JSON         NOT NULL,   -- [{"type":"emit_event","event":"OrderPlaced"},{"type":"decrement_inventory"}]
  priority        INT          NOT NULL DEFAULT 0,
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_action_transition (action_id, from_state, to_state),
  CONSTRAINT fk_at_action FOREIGN KEY (action_id) REFERENCES meta_action_definitions(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Explicit state transitions — state machine implementation';

-- ── KEYCLOAK INTEGRATION: Attribute Mappings ─────────────────────────────
-- Kết nối Keycloak claims → meta_field_definitions (để populate field từ token)
CREATE TABLE meta_keycloak_attribute_mappings (
  id                    BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  field_id              BIGINT UNSIGNED NOT NULL,   -- meta_field_definitions.id
  keycloak_claim_name   VARCHAR(80)  NOT NULL,      -- ví dụ: "preferred_industry", "tier", "department"
  claim_extraction_expr TEXT         NULL,           -- nếu claim nested: "roles[0]" hoặc "$.org.tier"
  transform_expr        TEXT         NULL,           -- transform value: "UPPER($)" hoặc "JSON_EXTRACT($, '$.value')"
  default_value         VARCHAR(255) NULL,
  is_required           TINYINT(1)   NOT NULL DEFAULT 0,   -- MUST có trong token
  created_at            TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_field_claim (field_id, keycloak_claim_name),
  KEY idx_keycloak_claim (keycloak_claim_name),
  CONSTRAINT fk_kcm_field FOREIGN KEY (field_id) REFERENCES meta_field_definitions(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Keycloak claim → field mapping — automatic population from JWT token';

-- ── SEGMENT & AUDIENCE DEFINITION ───────────────────────────────────────
-- Tổng quát hóa segment (thay vì hardcode "vip", "regular" ở mọi nơi)
CREATE TABLE meta_segments (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  segment_key     VARCHAR(60)  NOT NULL,   -- vip|regular|enterprise|seasonal|dormant
  display_name    VARCHAR(120) NOT NULL,
  description     TEXT         NULL,
  -- Rules để xác định segment (dựa trên keycloak attrs, purchase history, behavior)
  definition_json JSON         NOT NULL,   -- {"keycloak_attr":"tier","attr_eq":"premium"} hoặc {"spent_amount_gt":50000000}
  priority        INT          NOT NULL DEFAULT 0,
  active          TINYINT(1)   NOT NULL DEFAULT 1,
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_segment (segment_key),
  KEY idx_active (active)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Segment definition — used in pricing, visibility, actions';

-- ── BUSINESS LOGIC ENGINE: Computed Fields ────────────────────────────────
-- Fields có thể tính toán từ other fields hoặc từ events
CREATE TABLE meta_computed_fields (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  field_id        BIGINT UNSIGNED NOT NULL,   -- ref meta_field_definitions.id (với compute_expr)
  compute_type    VARCHAR(40)  NOT NULL,   -- expression|event_aggregation|projection
  compute_expr    TEXT         NOT NULL,   -- SQL: "base_price * (1 - discount_pct/100)" hoặc "SUM(qty) FROM cc_order_items"
  dependencies    JSON         NULL,       -- [{"field":"base_price"},{"field":"discount_pct"}] — invalidate cache if these change
  cache_ttl_sec   INT          NULL,       -- cache compute result for X seconds (NULL = no cache)
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_field_compute (field_id),
  CONSTRAINT fk_ccf_field FOREIGN KEY (field_id) REFERENCES meta_field_definitions(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Computed field formula engine';

-- ── VALIDATION RULE ENGINE ─────────────────────────────────────────────────
-- Reusable validation rules (thay vì hardcode)
CREATE TABLE meta_validation_rules (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  rule_key        VARCHAR(80)  NOT NULL,   -- vd: "email_format", "max_file_size_10mb", "unique_per_tenant"
  rule_name       VARCHAR(120) NOT NULL,
  rule_type       VARCHAR(40)  NOT NULL,   -- regex|range|enum|cross_field|custom_function|keycloak_attr
  rule_expr       TEXT         NOT NULL,   -- regex pattern, or range "0-100", or "keycloak_attr:tier IN ['premium','enterprise']"
  error_message   VARCHAR(255) NOT NULL,
  applicable_to   JSON         NULL,       -- [{"entity_type":"product"}, {"entity_type":"edu_course"}] — NULL = apply all
  created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_rule_key (rule_key),
  KEY idx_rule_type (rule_type)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Reusable validation rules';

-- M:N association: field_definitions ↔ validation_rules
CREATE TABLE meta_field_validations (
  field_id         BIGINT UNSIGNED NOT NULL,
  validation_id    BIGINT UNSIGNED NOT NULL,
  priority         INT          NOT NULL DEFAULT 0,
  PRIMARY KEY (field_id, validation_id),
  KEY idx_validation (validation_id),
  CONSTRAINT fk_fv_field FOREIGN KEY (field_id)        REFERENCES meta_field_definitions(id) ON DELETE CASCADE,
  CONSTRAINT fk_fv_validation FOREIGN KEY (validation_id) REFERENCES meta_validation_rules(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;


-- #####################################################################
-- LAYER 3 · EVENT STORE  (es_*)
-- Append-only. Không UPDATE, không DELETE.
-- Mọi thay đổi state là một event. State hiện tại = projection.
-- #####################################################################

-- Registry loại event
CREATE TABLE es_event_types (
  id               BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  event_name       VARCHAR(100) NOT NULL,  -- OrderPlaced|PaymentCaptured|BookingConfirmed|CourseEnrolled
  aggregate_type   VARCHAR(60)  NOT NULL,  -- order|payment|booking|enrollment|entity
  description      TEXT         NULL,
  payload_schema   JSON         NULL,      -- JSON Schema của payload (validation)
  created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_event_name (event_name)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Event stream — append-only, nguồn sự thật
CREATE TABLE es_events (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  event_id        CHAR(36)     NOT NULL,   -- UUID v4 idempotency key
  event_name      VARCHAR(100) NOT NULL,   -- OrderPlaced|InventoryDecremented|...
  aggregate_type  VARCHAR(60)  NOT NULL,   -- order|cart|entity|booking|enrollment
  aggregate_id    VARCHAR(64)  NOT NULL,   -- id của aggregate (có thể là BIGINT cast sang VARCHAR cho generic)
  sequence_no     BIGINT UNSIGNED NOT NULL DEFAULT 0,  -- sequence trong aggregate stream
  actor_type      VARCHAR(20)  NULL,       -- system|user|webhook
  actor_id        VARCHAR(64)  NULL,       -- iam_users.id hoặc system
  causation_id    CHAR(36)     NULL,       -- event_id gây ra event này
  correlation_id  CHAR(36)     NULL,       -- nhóm các event liên quan (1 request = 1 correlation_id)
  payload         JSON         NOT NULL,   -- dữ liệu event đầy đủ (snapshot tại thời điểm event)
  metadata        JSON         NULL,       -- context: ip, user_agent, tenant_id, template_code
  occurred_at     TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),  -- ms precision
  UNIQUE KEY uq_event_id (event_id),
  UNIQUE KEY uq_aggregate_seq (aggregate_type, aggregate_id, sequence_no),
  KEY idx_aggregate (aggregate_type, aggregate_id),
  KEY idx_event_name (event_name),
  KEY idx_occurred (occurred_at),
  KEY idx_correlation (correlation_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Event store — append-only, nguồn sự thật tuyệt đối';

-- Snapshot aggregate (tối ưu rebuild projection không cần replay toàn bộ)
CREATE TABLE es_snapshots (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  aggregate_type  VARCHAR(60) NOT NULL,
  aggregate_id    VARCHAR(64) NOT NULL,
  sequence_no     BIGINT UNSIGNED NOT NULL,  -- sequence_no của event gần nhất được include
  state_json      JSON        NOT NULL,      -- state đầy đủ tại thời điểm snapshot
  created_at      TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_snapshot (aggregate_type, aggregate_id),
  KEY idx_aggregate (aggregate_type, aggregate_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Snapshot để tăng tốc rebuild projection';

-- Dead letter queue — event xử lý thất bại
CREATE TABLE es_event_dlq (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  event_id     CHAR(36)    NOT NULL,
  handler      VARCHAR(120) NOT NULL,   -- tên projection/handler thất bại
  error        TEXT        NULL,
  attempts     INT         NOT NULL DEFAULT 1,
  last_attempt TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  resolved_at  TIMESTAMP   NULL,
  KEY idx_event (event_id),
  KEY idx_handler (handler)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;


-- #####################################################################
-- LAYER 4 · COMMERCE CORE  (cc_*)
-- Thin & polymorphic. Không biết ngành. item_type = meta_entity_definitions.entity_type
-- #####################################################################

-- Customer (bridge iam_users + guest)
CREATE TABLE cc_customers (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  user_id     BIGINT UNSIGNED NULL,   -- iam_users.id; NULL = guest
  email       VARCHAR(191) NULL,
  phone       VARCHAR(32)  NULL,
  full_name   VARCHAR(191) NULL,
  locale      VARCHAR(10)  NULL DEFAULT 'vi',
  status      VARCHAR(20)  NOT NULL DEFAULT 'active',   -- active|blocked|guest
  created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_user (user_id),
  KEY idx_email (email),
  CONSTRAINT fk_cust_user FOREIGN KEY (user_id) REFERENCES iam_users(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Address
CREATE TABLE cc_addresses (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  customer_id BIGINT UNSIGNED NOT NULL,
  type        VARCHAR(16)  NOT NULL DEFAULT 'shipping',   -- shipping|billing
  recipient   VARCHAR(191) NULL,
  phone       VARCHAR(32)  NULL,
  line1       VARCHAR(255) NULL,
  ward        VARCHAR(120) NULL,
  district    VARCHAR(120) NULL,
  province    VARCHAR(120) NULL,
  country     CHAR(2)      NOT NULL DEFAULT 'VN',
  postal_code VARCHAR(20)  NULL,
  is_default  TINYINT(1)   NOT NULL DEFAULT 0,
  created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_customer (customer_id),
  CONSTRAINT fk_addr_customer FOREIGN KEY (customer_id) REFERENCES cc_customers(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Coupon
CREATE TABLE cc_coupons (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  code            VARCHAR(64)   NOT NULL,
  type            VARCHAR(20)   NOT NULL,   -- percent|fixed|free_ship
  value           DECIMAL(15,2) NOT NULL DEFAULT 0,
  min_order       DECIMAL(15,2) NULL,
  usage_limit     INT           NULL,
  usage_per_cust  INT           NULL,
  used_count      INT           NOT NULL DEFAULT 0,
  applies_to_json JSON          NULL,   -- {"entity_type":"product","category_ids":[1,2]}
  starts_at       TIMESTAMP     NULL,
  ends_at         TIMESTAMP     NULL,
  status          VARCHAR(20)   NOT NULL DEFAULT 'active',
  created_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_code (code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Cart
CREATE TABLE cc_carts (
  id             BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  customer_id    BIGINT UNSIGNED NULL,
  session_token  VARCHAR(64)   NULL,
  currency       CHAR(3)       NOT NULL DEFAULT 'VND',
  status         VARCHAR(20)   NOT NULL DEFAULT 'active',   -- active|converted|abandoned
  subtotal       DECIMAL(15,2) NOT NULL DEFAULT 0,
  discount_total DECIMAL(15,2) NOT NULL DEFAULT 0,
  tax_total      DECIMAL(15,2) NOT NULL DEFAULT 0,
  shipping_total DECIMAL(15,2) NOT NULL DEFAULT 0,
  grand_total    DECIMAL(15,2) NOT NULL DEFAULT 0,
  expires_at     TIMESTAMP     NULL,
  created_at     TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at     TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_customer (customer_id),
  KEY idx_session (session_token),
  CONSTRAINT fk_cart_customer FOREIGN KEY (customer_id) REFERENCES cc_customers(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Cart items — polymorphic qua entity_type
CREATE TABLE cc_cart_items (
  id             BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  cart_id        BIGINT UNSIGNED NOT NULL,
  entity_type    VARCHAR(60)   NOT NULL,   -- trỏ meta_entity_definitions.entity_type (no FK)
  entity_id      BIGINT UNSIGNED NOT NULL,  -- trỏ meta_entities.id (no FK)
  name_snapshot  VARCHAR(191)  NULL,
  unit_price     DECIMAL(15,2) NOT NULL DEFAULT 0,
  qty            INT           NOT NULL DEFAULT 1,
  options_json   JSON          NULL,   -- topping, size, slot, addon — snapshot tại thời điểm thêm
  line_total     DECIMAL(15,2) NOT NULL DEFAULT 0,
  created_at     TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_cart (cart_id),
  KEY idx_entity (entity_type, entity_id),
  CONSTRAINT fk_ci_cart FOREIGN KEY (cart_id) REFERENCES cc_carts(id) ON DELETE CASCADE,
  CONSTRAINT chk_ci_qty CHECK (qty > 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Order
CREATE TABLE cc_orders (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  order_no        VARCHAR(32)   NOT NULL,
  customer_id     BIGINT UNSIGNED NULL,
  status          VARCHAR(32)   NOT NULL DEFAULT 'pending',
  -- pending|paid|processing|completed|cancelled|refunded
  currency        CHAR(3)       NOT NULL DEFAULT 'VND',
  subtotal        DECIMAL(15,2) NOT NULL DEFAULT 0,
  discount_total  DECIMAL(15,2) NOT NULL DEFAULT 0,
  tax_total       DECIMAL(15,2) NOT NULL DEFAULT 0,
  shipping_total  DECIMAL(15,2) NOT NULL DEFAULT 0,
  grand_total     DECIMAL(15,2) NOT NULL DEFAULT 0,
  coupon_id       BIGINT UNSIGNED NULL,
  billing_json    JSON          NULL,
  shipping_json   JSON          NULL,
  source_template VARCHAR(80)   NULL,
  note            TEXT          NULL,
  placed_at       TIMESTAMP     NULL,
  created_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_order_no (order_no),
  KEY idx_customer (customer_id),
  KEY idx_status (status),
  KEY idx_placed (placed_at),
  KEY idx_coupon (coupon_id),
  CONSTRAINT fk_order_customer FOREIGN KEY (customer_id) REFERENCES cc_customers(id),
  CONSTRAINT fk_order_coupon   FOREIGN KEY (coupon_id)   REFERENCES cc_coupons(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Order items — polymorphic qua entity_type (giống cart_items)
CREATE TABLE cc_order_items (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  order_id        BIGINT UNSIGNED NOT NULL,
  entity_type     VARCHAR(60)   NOT NULL,   -- no FK
  entity_id       BIGINT UNSIGNED NOT NULL,
  sku_snapshot    VARCHAR(64)   NULL,
  name_snapshot   VARCHAR(191)  NULL,
  unit_price      DECIMAL(15,2) NOT NULL DEFAULT 0,
  qty             INT           NOT NULL DEFAULT 1,
  options_json    JSON          NULL,
  line_total      DECIMAL(15,2) NOT NULL DEFAULT 0,
  fulfill_status  VARCHAR(32)   NOT NULL DEFAULT 'pending',
  -- pending|fulfilled|cancelled
  created_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_order (order_id),
  KEY idx_entity (entity_type, entity_id),
  CONSTRAINT fk_oi_order FOREIGN KEY (order_id) REFERENCES cc_orders(id),
  CONSTRAINT chk_oi_qty CHECK (qty > 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Payment
CREATE TABLE cc_payments (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  order_id     BIGINT UNSIGNED NOT NULL,
  gateway      VARCHAR(40)   NOT NULL,   -- vnpay|momo|zalopay|stripe|cod|bank_transfer
  method       VARCHAR(40)   NULL,
  amount       DECIMAL(15,2) NOT NULL,
  currency     CHAR(3)       NOT NULL DEFAULT 'VND',
  status       VARCHAR(32)   NOT NULL DEFAULT 'pending',
  -- pending|authorized|captured|failed|refunded
  txn_ref      VARCHAR(128)  NULL,
  payload_json JSON          NULL,
  captured_at  TIMESTAMP     NULL,
  created_at   TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at   TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_order (order_id),
  KEY idx_status (status),
  UNIQUE KEY uq_gateway_txn (gateway, txn_ref),
  CONSTRAINT fk_pay_order FOREIGN KEY (order_id) REFERENCES cc_orders(id),
  CONSTRAINT chk_pay_amount CHECK (amount >= 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Refund
CREATE TABLE cc_refunds (
  id         BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  payment_id BIGINT UNSIGNED NOT NULL,
  order_id   BIGINT UNSIGNED NOT NULL,
  amount     DECIMAL(15,2) NOT NULL,
  reason     VARCHAR(255)  NULL,
  status     VARCHAR(32)   NOT NULL DEFAULT 'pending',   -- pending|done|failed
  created_at TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_payment (payment_id),
  KEY idx_order (order_id),
  CONSTRAINT fk_ref_payment FOREIGN KEY (payment_id) REFERENCES cc_payments(id),
  CONSTRAINT fk_ref_order   FOREIGN KEY (order_id)   REFERENCES cc_orders(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Coupon redemption
CREATE TABLE cc_coupon_redemptions (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  coupon_id   BIGINT UNSIGNED NOT NULL,
  order_id    BIGINT UNSIGNED NOT NULL,
  customer_id BIGINT UNSIGNED NULL,
  amount      DECIMAL(15,2) NOT NULL DEFAULT 0,
  created_at  TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_coupon (coupon_id),
  KEY idx_order (order_id),
  CONSTRAINT fk_cr_coupon FOREIGN KEY (coupon_id) REFERENCES cc_coupons(id),
  CONSTRAINT fk_cr_order  FOREIGN KEY (order_id)  REFERENCES cc_orders(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Shipping method
CREATE TABLE cc_shipping_methods (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  code        VARCHAR(40)  NOT NULL,
  name        VARCHAR(120) NOT NULL,
  calc_type   VARCHAR(20)  NOT NULL DEFAULT 'flat',   -- flat|weight|zone|free
  config_json JSON         NULL,
  active      TINYINT(1)   NOT NULL DEFAULT 1,
  UNIQUE KEY uq_code (code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Tax rate
CREATE TABLE cc_tax_rates (
  id              BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  name            VARCHAR(120) NOT NULL,
  rate            DECIMAL(6,4) NOT NULL DEFAULT 0,   -- 0.1000 = 10%
  country         CHAR(2)      NULL,
  inclusive       TINYINT(1)   NOT NULL DEFAULT 1,
  applies_to_json JSON         NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Notification queue
CREATE TABLE cc_notifications (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  customer_id  BIGINT UNSIGNED NULL,
  channel      VARCHAR(20)  NOT NULL,   -- email|sms|zalo|push
  template_key VARCHAR(80)  NOT NULL,
  payload_json JSON         NULL,
  status       VARCHAR(20)  NOT NULL DEFAULT 'queued',   -- queued|sent|failed
  sent_at      TIMESTAMP    NULL,
  created_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_customer (customer_id),
  KEY idx_status (status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Module nào đang bật (mirror provisioning)
CREATE TABLE cc_modules (
  module_key   VARCHAR(40) NOT NULL PRIMARY KEY,
  version      VARCHAR(20) NOT NULL,
  status       VARCHAR(20) NOT NULL DEFAULT 'active',
  config_json  JSON        NULL,
  activated_at TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Site settings
CREATE TABLE cc_settings (
  setting_key VARCHAR(120) NOT NULL PRIMARY KEY,
  value_json  JSON         NULL,
  updated_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Inventory tổng quát (gắn với meta_entities.id thay vì variant hardcode)
CREATE TABLE cc_inventory (
  id            BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_id     BIGINT UNSIGNED NOT NULL,   -- meta_entities.id (product variant, etc.)
  location_code VARCHAR(40)  NULL,
  qty_on_hand   INT          NOT NULL DEFAULT 0,
  qty_reserved  INT          NOT NULL DEFAULT 0,
  reorder_point INT          NULL,
  track         TINYINT(1)   NOT NULL DEFAULT 1,
  updated_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  UNIQUE KEY uq_entity_loc (entity_id, location_code),
  KEY idx_entity (entity_id),
  CONSTRAINT fk_inv_entity FOREIGN KEY (entity_id) REFERENCES meta_entities(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Tồn kho tổng quát gắn với meta_entities';

-- Inventory movements
CREATE TABLE cc_inventory_movements (
  id         BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  entity_id  BIGINT UNSIGNED NOT NULL,
  delta      INT          NOT NULL,   -- + nhập / - xuất
  reason     VARCHAR(40)  NOT NULL,   -- sale|restock|adjust|return
  ref_type   VARCHAR(40)  NULL,       -- order|manual (polymorphic, no FK)
  ref_id     BIGINT UNSIGNED NULL,
  created_at TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_entity (entity_id),
  CONSTRAINT fk_invmov_entity FOREIGN KEY (entity_id) REFERENCES meta_entities(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Booking resource (tổng quát — thay cc_booking_resources hardcode)
CREATE TABLE cc_booking_resources (
  id            BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  resource_type VARCHAR(40)  NOT NULL,   -- staff|room|tutor|table|vehicle
  entity_id     BIGINT UNSIGNED NULL,    -- gắn meta_entities.id (no FK logic — polymorphic)
  name          VARCHAR(191) NOT NULL,
  capacity      INT          NOT NULL DEFAULT 1,
  active        TINYINT(1)   NOT NULL DEFAULT 1,
  config_json   JSON         NULL,
  KEY idx_entity (entity_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Booking availability rules
CREATE TABLE cc_booking_availability_rules (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  resource_id  BIGINT UNSIGNED NOT NULL,
  weekday      TINYINT NOT NULL,   -- 0=CN ... 6=T7
  start_time   TIME    NOT NULL,
  end_time     TIME    NOT NULL,
  slot_minutes INT     NOT NULL DEFAULT 30,
  valid_from   DATE    NULL,
  valid_to     DATE    NULL,
  KEY idx_resource (resource_id),
  CONSTRAINT fk_avail_res FOREIGN KEY (resource_id) REFERENCES cc_booking_resources(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Booking slots
CREATE TABLE cc_booking_slots (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  resource_id  BIGINT UNSIGNED NOT NULL,
  starts_at    TIMESTAMP NOT NULL,
  ends_at      TIMESTAMP NOT NULL,
  capacity     INT       NOT NULL DEFAULT 1,
  booked_count INT       NOT NULL DEFAULT 0,
  status       VARCHAR(20) NOT NULL DEFAULT 'open',   -- open|full|blocked
  source       VARCHAR(20) NOT NULL DEFAULT 'rule',   -- rule|manual
  KEY idx_resource_time (resource_id, starts_at),
  CONSTRAINT fk_slot_res FOREIGN KEY (resource_id) REFERENCES cc_booking_resources(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Booking reservations
CREATE TABLE cc_booking_reservations (
  id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  slot_id     BIGINT UNSIGNED NOT NULL,
  customer_id BIGINT UNSIGNED NOT NULL,
  order_id    BIGINT UNSIGNED NULL,
  entity_type VARCHAR(60)  NULL,   -- beauty_service|edu_course... (no FK)
  entity_id   BIGINT UNSIGNED NULL,
  party_size  INT          NOT NULL DEFAULT 1,
  status      VARCHAR(20)  NOT NULL DEFAULT 'pending',
  -- pending|confirmed|cancelled|no_show|completed
  created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY idx_slot (slot_id),
  KEY idx_customer (customer_id),
  KEY idx_order (order_id),
  KEY idx_entity (entity_type, entity_id),
  CONSTRAINT fk_resv_slot     FOREIGN KEY (slot_id)     REFERENCES cc_booking_slots(id),
  CONSTRAINT fk_resv_customer FOREIGN KEY (customer_id) REFERENCES cc_customers(id),
  CONSTRAINT fk_resv_order    FOREIGN KEY (order_id)    REFERENCES cc_orders(id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;


-- #####################################################################
-- LAYER 5 · PROJECTIONS / READ MODELS  (proj_*)
-- Tính từ event stream. Có thể rebuild bất kỳ lúc nào.
-- Không append-only — được UPDATE khi handler xử lý event.
-- #####################################################################

-- Projection state: handler nào đã xử lý đến event sequence nào
CREATE TABLE proj_checkpoints (
  handler_name   VARCHAR(120) NOT NULL PRIMARY KEY,
  last_event_id  BIGINT UNSIGNED NOT NULL DEFAULT 0,
  last_sequence  BIGINT UNSIGNED NOT NULL DEFAULT 0,
  updated_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Tracking vị trí xử lý event của từng projection handler';

-- Projection: trạng thái đơn hàng hiện tại
CREATE TABLE proj_order_state (
  order_id         BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  order_no         VARCHAR(32)   NOT NULL,
  customer_id      BIGINT UNSIGNED NULL,
  status           VARCHAR(32)   NOT NULL,
  grand_total      DECIMAL(15,2) NOT NULL DEFAULT 0,
  currency         CHAR(3)       NOT NULL DEFAULT 'VND',
  item_count       INT           NOT NULL DEFAULT 0,
  payment_status   VARCHAR(32)   NULL,
  fulfill_status   VARCHAR(32)   NULL,
  placed_at        TIMESTAMP     NULL,
  last_event_name  VARCHAR(100)  NULL,
  updated_at       TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_customer (customer_id),
  KEY idx_status (status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Projection: inventory hiện tại (tính từ inventory movement events)
CREATE TABLE proj_inventory_state (
  entity_id     BIGINT UNSIGNED NOT NULL,
  location_code VARCHAR(40)   NOT NULL,
  qty_available INT           NOT NULL DEFAULT 0,
  qty_reserved  INT           NOT NULL DEFAULT 0,
  updated_at    TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  PRIMARY KEY (entity_id, location_code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Projection: entity published view (search/listing)
CREATE TABLE proj_entity_published (
  entity_id    BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  entity_type  VARCHAR(60)   NOT NULL,
  slug         VARCHAR(191)  NULL,
  title        TEXT          NULL,
  price        DECIMAL(15,2) NULL,
  currency     CHAR(3)       NULL DEFAULT 'VND',
  thumbnail    VARCHAR(512)  NULL,
  status       VARCHAR(20)   NOT NULL DEFAULT 'published',
  published_at TIMESTAMP     NULL,
  search_text  TEXT          NULL,   -- denormalized cho FULLTEXT index
  extra_json   JSON          NULL,   -- extra fields tuỳ entity_type
  updated_at   TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_entity_type (entity_type, status),
  FULLTEXT KEY ft_search (search_text)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Read model cho listing/search — rebuilt từ events';

-- Projection: booking slot availability view
CREATE TABLE proj_slot_availability (
  slot_id       BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  resource_id   BIGINT UNSIGNED NOT NULL,
  starts_at     TIMESTAMP     NOT NULL,
  ends_at       TIMESTAMP     NOT NULL,
  capacity      INT           NOT NULL,
  booked_count  INT           NOT NULL DEFAULT 0,
  available     INT           GENERATED ALWAYS AS (capacity - booked_count) STORED,
  status        VARCHAR(20)   NOT NULL,
  updated_at    TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_resource_time (resource_id, starts_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Projection: enrollment/registration per student
CREATE TABLE proj_student_enrollments (
  id           BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  customer_id  BIGINT UNSIGNED NOT NULL,
  entity_type  VARCHAR(60)   NOT NULL,   -- course|exam
  entity_id    BIGINT UNSIGNED NOT NULL,
  order_id     BIGINT UNSIGNED NULL,
  status       VARCHAR(20)   NOT NULL,
  progress     DECIMAL(5,2)  NOT NULL DEFAULT 0,
  enrolled_at  TIMESTAMP     NULL,
  completed_at TIMESTAMP     NULL,
  updated_at   TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY idx_customer (customer_id),
  KEY idx_entity (entity_type, entity_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;


-- #####################################################################
-- LAYER 6 · BUILDER LINK  (bldr_*)
-- Nối WP content ↔ data layer — template không cần viết code.
-- #####################################################################

CREATE TABLE bldr_template_instance (
  id            BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  template_code VARCHAR(80) NOT NULL,
  version       VARCHAR(20) NOT NULL,
  manifest_json JSON        NOT NULL,
  installed_at  TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE bldr_bindings (
  id             BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  wp_object_type VARCHAR(20)  NOT NULL,    -- page|post|block
  wp_object_id   BIGINT UNSIGNED NOT NULL, -- ref WP (no FK)
  binding_key    VARCHAR(80)  NOT NULL,    -- product_list|course_grid|booking_form...
  source_module  VARCHAR(40)  NOT NULL,    -- retail|edu|booking...
  entity_type    VARCHAR(60)  NULL,        -- filter theo entity_type
  query_json     JSON         NOT NULL,    -- filter, sort, limit
  params_json    JSON         NULL,
  KEY idx_object (wp_object_type, wp_object_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;


-- #####################################################################
-- SEED DATA — meta_entity_definitions + meta_field_definitions
-- Thay thế bảng hardcode từng ngành
-- #####################################################################

-- Entity type definitions
INSERT INTO meta_entity_definitions
  (entity_type, module_key, display_name, is_sellable, is_bookable, has_variants, has_inventory, has_recipe)
VALUES
  ('product',           'retail',  'Sản phẩm',          1, 0, 1, 1, 0),
  ('product_variant',   'retail',  'Biến thể sản phẩm', 1, 0, 0, 1, 0),
  ('fnb_item',          'fnb',     'Món F&B',            1, 0, 1, 1, 1),
  ('beauty_service',    'beauty',  'Dịch vụ làm đẹp',   1, 1, 0, 0, 0),
  ('beauty_addon',      'beauty',  'Dịch vụ bổ sung',   1, 0, 0, 0, 0),
  ('beauty_staff',      'beauty',  'Nhân viên',          0, 1, 0, 0, 0),
  ('edu_course',        'edu',     'Khóa học',           1, 0, 0, 0, 0),
  ('edu_exam',          'edu',     'Kỳ thi',             1, 0, 0, 0, 0),
  ('edu_instructor',    'edu',     'Giảng viên/Gia sư',  0, 1, 0, 0, 0),
  ('booking_resource',  'booking', 'Tài nguyên đặt lịch',0, 1, 0, 0, 0);

-- Field definitions — product
INSERT INTO meta_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, is_searchable, is_filterable, is_sortable, group_name)
VALUES
  ('product', 'title',       'Tên sản phẩm',  'string',  1, 1, 0, 1, 'General'),
  ('product', 'description', 'Mô tả',         'text',    0, 1, 0, 0, 'General'),
  ('product', 'base_price',  'Giá cơ bản',    'decimal', 0, 0, 1, 1, 'Pricing'),
  ('product', 'brand_id',    'Thương hiệu',   'entity_ref', 0, 0, 1, 0, 'General'),
  ('product', 'sku',         'SKU',           'string',  0, 1, 0, 0, 'Inventory'),
  ('product', 'weight_gram', 'Khối lượng (g)','integer', 0, 0, 0, 0, 'Shipping'),
  ('product', 'tax_class',   'Nhóm thuế',     'string',  0, 0, 1, 0, 'Pricing'),
  ('product', 'status',      'Trạng thái',    'string',  1, 0, 1, 0, 'General');

-- Field definitions — edu_course
INSERT INTO meta_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, is_searchable, is_filterable, is_sortable, group_name)
VALUES
  ('edu_course', 'title',         'Tên khóa học', 'string',  1, 1, 0, 1, 'General'),
  ('edu_course', 'description',   'Mô tả',        'text',    0, 1, 0, 0, 'General'),
  ('edu_course', 'price',         'Học phí',      'decimal', 1, 0, 1, 1, 'Pricing'),
  ('edu_course', 'type',          'Loại',         'string',  1, 0, 1, 0, 'General'),
  ('edu_course', 'instructor_id', 'Giảng viên',   'entity_ref', 0, 0, 1, 0, 'General'),
  ('edu_course', 'capacity',      'Sĩ số',        'integer', 0, 0, 0, 1, 'General'),
  ('edu_course', 'starts_at',     'Ngày khai giảng','timestamp',0,0, 1, 1, 'Schedule'),
  ('edu_course', 'ends_at',       'Ngày kết thúc','timestamp',0, 0, 1, 0, 'Schedule'),
  ('edu_course', 'level',         'Cấp độ',       'string',  0, 0, 1, 0, 'General');

-- Field definitions — beauty_service
INSERT INTO meta_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, is_searchable, is_filterable, is_sortable, group_name)
VALUES
  ('beauty_service', 'title',        'Tên dịch vụ',   'string',  1, 1, 0, 1, 'General'),
  ('beauty_service', 'price',        'Giá',           'decimal', 1, 0, 1, 1, 'Pricing'),
  ('beauty_service', 'duration_min', 'Thời lượng (ph)','integer',1, 0, 1, 1, 'General'),
  ('beauty_service', 'category',     'Danh mục',      'string',  0, 0, 1, 0, 'General'),
  ('beauty_service', 'needs_booking','Cần đặt lịch',  'boolean', 1, 0, 1, 0, 'Settings');

-- Action definitions — TỔNG QUÁT + KEYCLOAK + SEGMENT AWARE
INSERT INTO meta_action_definitions
  (action_key, entity_type, display_name, from_states, to_state, preconditions, side_effects, required_perms, is_reversible, rollback_action, audit_enabled, segment_rules)
VALUES
  ('place_order', 'order', 'Đặt hàng',
    JSON_ARRAY('pending'),
    'placed',
    JSON_OBJECT('min_items', 1),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'OrderPlaced'),
      JSON_OBJECT('type', 'reserve_inventory'),
      JSON_OBJECT('type', 'send_notification', 'channel', 'email')
    ),
    JSON_ARRAY('order:create'),
    0, 'cancel_order', 1,
    JSON_OBJECT(
      'vip', JSON_OBJECT('to_state', 'priority_placed', 'skip_payment_confirmation', true),
      'regular', JSON_OBJECT('to_state', 'placed')
    )),

  ('confirm_payment', 'order', 'Xác nhận thanh toán',
    JSON_ARRAY('placed', 'processing'),
    'paid',
    JSON_OBJECT('keycloak_attr', 'tier', 'attr_in', JSON_ARRAY('premium', 'enterprise')),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'PaymentCaptured'),
      JSON_OBJECT('type', 'confirm_inventory_reservation'),
      JSON_OBJECT('type', 'send_notification', 'channel', 'sms')
    ),
    JSON_ARRAY('payment:capture'),
    1, 'cancel_payment', 1, NULL),

  ('cancel_order', 'order', 'Huỷ đơn',
    JSON_ARRAY('pending', 'placed', 'paid'),
    'cancelled',
    JSON_OBJECT('requires_permission', 'order:cancel'),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'OrderCancelled'),
      JSON_OBJECT('type', 'release_inventory'),
      JSON_OBJECT('type', 'trigger_refund'),
      JSON_OBJECT('type', 'send_notification', 'template', 'order_cancelled_email')
    ),
    JSON_ARRAY('order:cancel'),
    1, 'reopen_order', 1, NULL),

  ('confirm_booking', 'booking', 'Xác nhận đặt lịch',
    JSON_ARRAY('pending'),
    'confirmed',
    JSON_OBJECT('slot_available', true),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'BookingConfirmed'),
      JSON_OBJECT('type', 'decrement_slot_capacity'),
      JSON_OBJECT('type', 'send_notification', 'channel', 'email', 'to_resource_owner', true)
    ),
    JSON_ARRAY('booking:confirm'),
    1, 'cancel_booking', 1, NULL),

  ('enroll_course', 'edu_course', 'Đăng ký khóa học',
    JSON_ARRAY('paid'),
    'enrolled',
    JSON_OBJECT('keycloak_attr', 'preferred_industry', 'attr_eq', 'edu'),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'StudentEnrolled'),
      JSON_OBJECT('type', 'create_enrollment_record'),
      JSON_OBJECT('type', 'send_notification', 'template', 'welcome_course_email'),
      JSON_OBJECT('type', 'grant_resource_access', 'resource_type', 'course_materials')
    ),
    JSON_ARRAY('enrollment:create'),
    1, 'unenroll_course', 1, NULL),

  ('publish_entity', NULL, 'Xuất bản',
    JSON_ARRAY('draft', 'archived'),
    'published',
    JSON_OBJECT('all_required_fields_filled', true, 'no_validation_errors', true),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'EntityPublished'),
      JSON_OBJECT('type', 'update_search_index'),
      JSON_OBJECT('type', 'update_projection', 'projection', 'proj_entity_published'),
      JSON_OBJECT('type', 'send_notification', 'to_followers', true)
    ),
    JSON_ARRAY('entity:publish'),
    1, 'archive_entity', 1, NULL),

  ('refund', 'payment', 'Hoàn tiền',
    JSON_ARRAY('captured', 'paid'),
    'refunded',
    JSON_OBJECT('payment_method_supports_refund', true),
    JSON_ARRAY(
      JSON_OBJECT('type', 'emit_event', 'event', 'PaymentRefunded'),
      JSON_OBJECT('type', 'call_gateway_api', 'gateway_action', 'refund'),
      JSON_OBJECT('type', 'send_notification', 'channel', 'email', 'template', 'refund_confirmation')
    ),
    JSON_ARRAY('payment:refund'),
    0, NULL, 1, NULL);

-- IAM seed roles
INSERT INTO iam_roles (code, name, scope) VALUES
  ('super_admin', 'Super Admin',  'global'),
  ('admin',       'Admin',        'tenant'),
  ('manager',     'Manager',      'tenant'),
  ('staff',       'Staff',        'tenant'),
  ('customer',    'Customer',     'tenant'),
  ('guest',       'Guest',        'tenant');

-- Segment definitions — used in pricing, visibility, actions
INSERT INTO meta_segments (segment_key, display_name, definition_json, priority, active) VALUES
  ('vip', 'VIP Customer',
    JSON_OBJECT('or', JSON_ARRAY(
      JSON_OBJECT('keycloak_attr', 'tier', 'attr_eq', 'premium'),
      JSON_OBJECT('spent_amount_gt', 50000000),
      JSON_OBJECT('order_count_gt', 20)
    )),
    10, 1),
  ('enterprise', 'Enterprise',
    JSON_OBJECT('keycloak_attr', 'tier', 'attr_eq', 'enterprise'),
    20, 1),
  ('regular', 'Regular Customer',
    JSON_OBJECT('default', true),
    0, 1);

-- Keycloak attribute mappings — connect JWT claims to fields
INSERT INTO meta_keycloak_attribute_mappings (field_id, keycloak_claim_name, transform_expr, default_value, is_required)
SELECT id, 'preferred_industry', 'UPPER($)', 'RETAIL', 0
FROM meta_field_definitions WHERE field_key = 'preferred_industry' AND entity_type = 'product'
LIMIT 1
ON DUPLICATE KEY UPDATE keycloak_claim_name = VALUES(keycloak_claim_name);

-- Validation rules — reusable across fields
INSERT INTO meta_validation_rules (rule_key, rule_name, rule_type, rule_expr, error_message, applicable_to) VALUES
  ('email_format', 'Valid Email', 'regex', '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Z|a-z]{2,}$', 'Email không hợp lệ', NULL),
  ('phone_format', 'Valid Phone', 'regex', '^\\+?[0-9]{8,15}$', 'Số điện thoại không hợp lệ', NULL),
  ('price_positive', 'Positive Price', 'range', '0-9999999999', 'Giá phải > 0', JSON_ARRAY(JSON_OBJECT('entity_type', 'product'))),
  ('unique_per_tenant', 'Unique Per Tenant', 'custom_function', 'CHECK_UNIQUE_TENANT($)', 'Giá trị này đã tồn tại', NULL),
  ('keycloak_tier_valid', 'Valid Keycloak Tier', 'keycloak_attr', 'tier IN [\'starter\',\'standard\',\'premium\',\'enterprise\']', 'Tier không hợp lệ', NULL);


-- ── SEED: CATEGORY DEFINITIONS ───────────────────────────────────────
-- Mỗi entity_type có config category riêng.
INSERT INTO meta_category_definitions
  (entity_type, display_name, allow_multiple, max_depth, display_mode)
VALUES
  ('product',          'Danh mục sản phẩm',      1, 4, 'tree'),
  ('fnb_item',         'Danh mục món ăn/đồ uống', 1, 3, 'grid'),
  ('beauty_service',   'Nhóm dịch vụ làm đẹp',   1, 2, 'grid'),
  ('edu_course',       'Chủ đề khóa học',         1, 3, 'tree'),
  ('edu_exam',         'Môn thi / Kỳ thi',        1, 2, 'flat'),
  ('booking_resource', 'Loại tài nguyên đặt lịch',0, 2, 'flat');

-- ── SEED: CATEGORY FIELD DEFINITIONS ─────────────────────────────────
-- Retail / Product categories — cần banner, commission, display layout
INSERT INTO meta_category_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, ui_widget, group_name)
VALUES
  ('product', 'banner_image',    'Ảnh banner',         'media_ref', 0, 'mediaupload', 'Display'),
  ('product', 'icon',            'Icon danh mục',      'string',    0, 'text',        'Display'),
  ('product', 'commission_rate', 'Tỉ lệ hoa hồng (%)', 'decimal',  0, 'number',      'Rules'),
  ('product', 'tax_class',       'Nhóm thuế mặc định', 'string',   0, 'select',      'Rules'),
  ('product', 'display_layout',  'Kiểu hiển thị',      'string',   0, 'select',      'Display'),
  -- layout options: grid2|grid3|grid4|list
  ('product', 'seo_keywords',    'Từ khóa SEO',        'text',     0, 'textarea',    'SEO'),
  ('product', 'promo_label',     'Nhãn khuyến mãi',    'string',   0, 'text',        'Display');

-- F&B categories — cần thời gian phục vụ, tag dị ứng, calories
INSERT INTO meta_category_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, ui_widget, group_name)
VALUES
  ('fnb_item', 'banner_image',     'Ảnh banner',          'media_ref', 0, 'mediaupload', 'Display'),
  ('fnb_item', 'available_from',   'Phục vụ từ giờ',      'string',    0, 'text',        'Rules'),
  ('fnb_item', 'available_to',     'Phục vụ đến giờ',     'string',    0, 'text',        'Rules'),
  ('fnb_item', 'avg_calories',     'Calo trung bình',     'integer',   0, 'number',      'General'),
  ('fnb_item', 'allergen_tags',    'Cảnh báo dị ứng',     'json',      0, 'json',        'Rules'),
  -- vd: ["gluten","dairy","nuts"]
  ('fnb_item', 'is_vegetarian',    'Món chay',            'boolean',   0, 'toggle',      'General'),
  ('fnb_item', 'is_spicy',         'Có cay',              'boolean',   0, 'toggle',      'General'),
  ('fnb_item', 'prep_time_min',    'Thời gian chuẩn bị (ph)', 'integer',0,'number',     'Rules');

-- Beauty categories — cần skin_type, gender, duration
INSERT INTO meta_category_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, ui_widget, group_name)
VALUES
  ('beauty_service', 'banner_image',    'Ảnh banner',          'media_ref', 0, 'mediaupload', 'Display'),
  ('beauty_service', 'target_gender',   'Đối tượng giới tính', 'string',    0, 'select',      'General'),
  -- all|female|male
  ('beauty_service', 'target_skin',     'Loại da phù hợp',     'json',      0, 'json',        'General'),
  -- ["dry","oily","combination","sensitive"]
  ('beauty_service', 'min_age',         'Độ tuổi tối thiểu',   'integer',   0, 'number',      'Rules'),
  ('beauty_service', 'featured_image',  'Ảnh nổi bật',         'media_ref', 0, 'mediaupload', 'Display'),
  ('beauty_service', 'promo_badge',     'Nhãn nổi bật',        'string',    0, 'text',        'Display');

-- Education categories — cần level, subject area, age group
INSERT INTO meta_category_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, ui_widget, group_name)
VALUES
  ('edu_course', 'banner_image',   'Ảnh banner',            'media_ref', 0, 'mediaupload', 'Display'),
  ('edu_course', 'subject_area',   'Lĩnh vực',              'string',    0, 'text',        'General'),
  ('edu_course', 'target_level',   'Trình độ mục tiêu',     'string',    0, 'select',      'General'),
  -- beginner|intermediate|advanced|all
  ('edu_course', 'age_group',      'Nhóm tuổi',             'string',    0, 'select',      'General'),
  -- kids|teen|adult|all
  ('edu_course', 'cert_type',      'Loại chứng chỉ cấp',    'string',    0, 'text',        'Rules'),
  ('edu_course', 'prerequisites',  'Điều kiện học trước',   'text',      0, 'textarea',    'Rules'),
  ('edu_course', 'skill_tags',     'Kỹ năng đạt được',      'json',      0, 'json',        'General'),
  ('edu_course', 'pass_rate',      'Tỉ lệ đạt (%)',         'decimal',   0, 'number',      'General');

-- Exam categories
INSERT INTO meta_category_field_definitions
  (entity_type, field_key, display_name, field_type, is_required, ui_widget, group_name)
VALUES
  ('edu_exam', 'exam_board',      'Hội đồng thi',          'string',  0, 'text',   'General'),
  ('edu_exam', 'passing_score',   'Điểm đậu',              'decimal', 0, 'number', 'Rules'),
  ('edu_exam', 'duration_min',    'Thời lượng thi (ph)',   'integer', 0, 'number', 'General'),
  ('edu_exam', 'format',          'Hình thức thi',         'string',  0, 'select', 'General'),
  -- online|offline|hybrid
  ('edu_exam', 'result_release',  'Thời gian công bố kết quả', 'string', 0, 'text', 'Rules');


SET FOREIGN_KEY_CHECKS = 1;

-- =====================================================================
-- HẾT.
-- File này = SUPERSET tham chiếu.
-- Provisioner tạo per-site DB gồm Layer 1–6 theo ctrl_template_modules.
-- Mỗi Layer = bộ migration riêng theo ctrl_module_catalog.migrations_uri.
-- =====================================================================
