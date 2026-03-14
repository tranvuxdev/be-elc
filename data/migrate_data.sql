-- ============================================================
-- MIGRATION SCRIPT: WordPress → Clean Schema
-- Source:  schema dienmayelc_dbx (78 tables WordPress)
-- Target:  schema elc (6 tables sạch)
-- Chạy:    docker exec elc_data psql -U wp_user -d elc_data -f /migrate_to_clean.sql
-- ============================================================

-- ============================================================
-- BƯỚC 1: Tạo schema mới
-- Lý do: tách hoàn toàn với WordPress schema, không đụng source
-- ============================================================
DROP SCHEMA IF EXISTS elc CASCADE;
CREATE SCHEMA elc;

-- ============================================================
-- BƯỚC 2: Tạo các tables sạch
-- Design theo business logic, không theo WordPress structure
-- ============================================================

-- POSTS: chứa bài viết + pages
-- Lấy từ wp_posts WHERE post_type IN ('post','page')
CREATE TABLE elc.posts (
    id           SERIAL PRIMARY KEY,
    wp_id        BIGINT UNIQUE,          -- giữ lại để debug/trace
    slug         TEXT UNIQUE NOT NULL,   -- post_name → URL
    title        TEXT NOT NULL,          -- post_title
    content      TEXT,                   -- post_content (HTML)
    excerpt      TEXT,                   -- post_excerpt
    post_type    TEXT NOT NULL,          -- 'post' hoặc 'page'
    published_at TIMESTAMPTZ             -- post_date
);

-- PRODUCTS: chứa sản phẩm
-- Lấy từ wp_posts WHERE post_type = 'product'
-- Meta fields (_price, _sku, _thumbnail_id) flatten vào đây
CREATE TABLE elc.products (
    id           SERIAL PRIMARY KEY,
    wp_id        BIGINT UNIQUE,
    slug         TEXT UNIQUE NOT NULL,   -- post_name
    title        TEXT NOT NULL,          -- post_title
    description  TEXT,                   -- post_content
    excerpt      TEXT,                   -- post_excerpt (specs ngắn)
    price        NUMERIC,                -- wp_postmeta _price (nullable = giá liên hệ)
    sku          TEXT,                   -- wp_postmeta _sku
    thumbnail_id BIGINT,                 -- wp_postmeta _thumbnail_id → FK tới elc.media
    published_at TIMESTAMPTZ
);

-- CATEGORIES: danh mục sản phẩm, hỗ trợ nested (parent_id)
-- Lấy từ wp_terms JOIN wp_term_taxonomy WHERE taxonomy = 'product_cat'
CREATE TABLE elc.categories (
    id        SERIAL PRIMARY KEY,
    wp_id     BIGINT UNIQUE,             -- term_id gốc
    slug      TEXT UNIQUE NOT NULL,      -- terms.slug
    name      TEXT NOT NULL,             -- terms.name
    parent_id INT REFERENCES elc.categories(id) -- nested category
);

-- PRODUCT_CATEGORIES: many-to-many product ↔ category
-- Lấy từ wp_term_relationships JOIN wp_term_taxonomy
CREATE TABLE elc.product_categories (
    product_id  INT NOT NULL REFERENCES elc.products(id),
    category_id INT NOT NULL REFERENCES elc.categories(id),
    PRIMARY KEY (product_id, category_id)
);

-- MEDIA: file ảnh
-- Lấy từ wp_posts WHERE post_type = 'attachment'
-- URL thực tế nằm trong guid (full URL)
CREATE TABLE elc.media (
    id        SERIAL PRIMARY KEY,
    wp_id     BIGINT UNIQUE,
    filename  TEXT NOT NULL,             -- tên file
    url_path  TEXT NOT NULL,             -- /wp-content/uploads/2023/05/anh.jpg
    post_id   BIGINT                     -- thuộc về post/product nào
);

-- ============================================================
-- BƯỚC 3: INSERT data
-- ============================================================

-- ------------------------------------------------------------
-- 3A. CATEGORIES trước (vì products cần FK tới categories)
-- Lý do INSERT 2 lần: lần 1 insert tất cả với parent_id = NULL
--                     lần 2 update parent_id sau khi tất cả đã có ID
-- ------------------------------------------------------------
INSERT INTO elc.categories (wp_id, slug, name, parent_id)
SELECT
    t.term_id,
    t.slug,
    t.name,
    NULL  -- set parent sau
FROM dienmayelc_dbx.wp_terms t
JOIN dienmayelc_dbx.wp_term_taxonomy tt ON t.term_id = tt.term_id
WHERE tt.taxonomy = 'product_cat'
  AND t.slug != 'khong-phan-loai';  -- bỏ "Chưa phân loại" mặc định của WooCommerce

-- Update parent_id: wp_term_taxonomy.parent chứa term_id của parent
UPDATE elc.categories c
SET parent_id = parent_cat.id
FROM (
    SELECT
        t.term_id   as child_wp_id,
        tt.parent   as parent_wp_id
    FROM dienmayelc_dbx.wp_terms t
    JOIN dienmayelc_dbx.wp_term_taxonomy tt ON t.term_id = tt.term_id
    WHERE tt.taxonomy = 'product_cat'
      AND tt.parent != 0
) rel
JOIN elc.categories parent_cat ON parent_cat.wp_id = rel.parent_wp_id
WHERE c.wp_id = rel.child_wp_id;

-- ------------------------------------------------------------
-- 3B. MEDIA
-- guid = 'https://dienmayelc.com.vn/wp-content/uploads/2023/05/anh.jpg'
-- url_path = '/wp-content/uploads/2023/05/anh.jpg'
-- ------------------------------------------------------------
INSERT INTO elc.media (wp_id, filename, url_path, post_id)
SELECT
    p.id,
    REVERSE(SPLIT_PART(REVERSE(p.guid), '/', 1)),  -- lấy tên file từ cuối URL
    REPLACE(p.guid, 'https://dienmayelc.com.vn', ''),
    CASE WHEN p.post_parent = 0 THEN NULL ELSE p.post_parent END
FROM dienmayelc_dbx.wp_posts p
WHERE p.post_type = 'attachment'
  AND p.post_status = 'inherit'
  AND p.guid IS NOT NULL
  AND p.guid != '';

-- ------------------------------------------------------------
-- 3C. POSTS (bài viết + pages)
-- Chỉ lấy publish, bỏ revision/draft/attachment
-- ------------------------------------------------------------
INSERT INTO elc.posts (wp_id, slug, title, content, excerpt, post_type, published_at)
SELECT
    p.id,
    p.post_name,
    p.post_title,
    p.post_content,
    NULLIF(p.post_excerpt, ''),
    p.post_type,
    p.post_date
FROM dienmayelc_dbx.wp_posts p
WHERE p.post_type IN ('post', 'page')
  AND p.post_status = 'publish'
  AND p.post_name != '';

-- ------------------------------------------------------------
-- 3D. PRODUCTS
-- Flatten _price, _sku, _thumbnail_id từ wp_postmeta vào 1 row
-- NULLIF(_price, '') → price = NULL nghĩa là "Giá liên hệ"
-- ------------------------------------------------------------
INSERT INTO elc.products (wp_id, slug, title, description, excerpt, price, sku, thumbnail_id, published_at)
SELECT
    p.id,
    p.post_name,
    p.post_title,
    p.post_content,
    NULLIF(p.post_excerpt, ''),
    NULLIF(
        MAX(CASE WHEN pm.meta_key = '_price' THEN pm.meta_value END),
        ''
    )::NUMERIC,
    NULLIF(
        MAX(CASE WHEN pm.meta_key = '_sku' THEN pm.meta_value END),
        ''
    ),
    NULLIF(
        MAX(CASE WHEN pm.meta_key = '_thumbnail_id' THEN pm.meta_value END),
        ''
    )::BIGINT,
    p.post_date
FROM dienmayelc_dbx.wp_posts p
LEFT JOIN dienmayelc_dbx.wp_postmeta pm ON p.id = pm.post_id
    AND pm.meta_key IN ('_price', '_sku', '_thumbnail_id')
WHERE p.post_type = 'product'
  AND p.post_status = 'publish'
  AND p.post_name != ''
GROUP BY p.id, p.post_name, p.post_title, p.post_content, p.post_excerpt, p.post_date;

-- ------------------------------------------------------------
-- 3E. PRODUCT_CATEGORIES
-- wp_term_relationships.object_id = product wp_id
-- join về elc tables để lấy clean IDs
-- ------------------------------------------------------------
INSERT INTO elc.product_categories (product_id, category_id)
SELECT DISTINCT
    prod.id,
    cat.id
FROM dienmayelc_dbx.wp_term_relationships tr
JOIN dienmayelc_dbx.wp_term_taxonomy tt ON tr.term_taxonomy_id = tt.term_taxonomy_id
JOIN elc.products prod ON prod.wp_id = tr.object_id
JOIN elc.categories cat ON cat.wp_id = tt.term_id
WHERE tt.taxonomy = 'product_cat';

-- ============================================================
-- BƯỚC 4: Verify kết quả
-- ============================================================
SELECT 'posts'              as table_name, COUNT(*) as total FROM elc.posts
UNION ALL
SELECT 'products',                          COUNT(*) FROM elc.products
UNION ALL
SELECT 'categories',                        COUNT(*) FROM elc.categories
UNION ALL
SELECT 'product_categories',                COUNT(*) FROM elc.product_categories
UNION ALL
SELECT 'media',                             COUNT(*) FROM elc.media
ORDER BY table_name;
