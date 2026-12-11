-- For an existing imba_project_memberships table that lacks grant_id.
-- Check PRAGMA table_info(imba_project_memberships) before applying this once.
ALTER TABLE imba_project_memberships ADD COLUMN grant_id TEXT;
