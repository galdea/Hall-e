-- Existing databases: apply only statements for columns missing from
-- PRAGMA table_info(imba_project_invitations). New invitations record their
-- issuer. A legacy unconsumed invitation can be reissued by a current admin.
ALTER TABLE imba_project_invitations ADD COLUMN issued_by_user_id TEXT;
ALTER TABLE imba_project_invitations ADD COLUMN issuer_grant_id TEXT;
ALTER TABLE imba_project_invitations ADD COLUMN issuer_grant_revision INTEGER;
