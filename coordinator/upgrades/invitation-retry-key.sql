-- Run once on an existing imba_project_invitations table that lacks retry_key.
ALTER TABLE imba_project_invitations ADD COLUMN retry_key TEXT;
CREATE INDEX IF NOT EXISTS idx_imba_invitation_retry ON imba_project_invitations(retry_key);
