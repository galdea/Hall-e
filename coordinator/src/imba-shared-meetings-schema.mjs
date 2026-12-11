// ADR 0012 revision 4. A shared meeting is one small record: "this meeting of the owner is shared
// with this project". It holds no transcript, title or date; those are read from the owner's own
// meeting each time. A record goes away in the same statement as whatever made it invalid, so the
// summary it carries never outlives the sharing, and nothing waits for a later request.
export const SHARED_MEETINGS_TABLE = `
  CREATE TABLE IF NOT EXISTS imba_shared_meetings (
    owner_user_id TEXT NOT NULL,
    project_id    TEXT NOT NULL,
    meeting_id    TEXT NOT NULL,
    recording_id  TEXT NOT NULL,
    summary_md    TEXT NOT NULL DEFAULT '',
    shared_at     TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    PRIMARY KEY (owner_user_id, project_id, meeting_id)
  )`;

const gone = where => `DELETE FROM imba_shared_meetings WHERE ${where};`;
const sameMeeting = row => `owner_user_id=${row}.user_id AND meeting_id=lower(${row}.meeting_id)`;

// Triggers whose table is another imba table: always safe to create after the tables above.
export const SHARED_MEETINGS_IMBA_TRIGGERS = [
  // The owner turns the project's switch off, or the row goes with the project or the account.
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_switch_off AFTER UPDATE ON imba_project_auto_share
     WHEN NEW.auto_share_project_meetings<>1
     BEGIN ${gone("owner_user_id=NEW.user_id AND lower(project_id)=lower(NEW.project_id)")} END`,
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_switch_gone AFTER DELETE ON imba_project_auto_share
     BEGIN ${gone("owner_user_id=OLD.user_id AND lower(project_id)=lower(OLD.project_id)")} END`,
  // A meeting marked private is private under every project, whichever one it was marked in.
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_private_new AFTER INSERT ON imba_meeting_visibility
     WHEN NEW.visibility_mode='private_override'
     BEGIN ${gone("owner_user_id=NEW.owner_user_id AND meeting_id=lower(NEW.meeting_id)")} END`,
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_private_set AFTER UPDATE ON imba_meeting_visibility
     WHEN NEW.visibility_mode='private_override'
     BEGIN ${gone("owner_user_id=NEW.owner_user_id AND meeting_id=lower(NEW.meeting_id)")} END`,
  // The project stops being shared, or changes hands: records never move to another owner.
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_project_gone AFTER DELETE ON imba_shared_projects
     BEGIN ${gone("lower(project_id)=lower(OLD.project_id)")} END`,
  // The switch is the owner's decision, so nobody inherits one: whoever becomes owner starts with
  // it off, even if they had turned on a row of their own as a member.
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_project_moved AFTER UPDATE OF owner_user_id ON imba_shared_projects
     WHEN NEW.owner_user_id<>OLD.owner_user_id
     BEGIN ${gone("lower(project_id)=lower(OLD.project_id)")}
       UPDATE imba_project_auto_share SET auto_share_project_meetings=0, sharing_since=NULL
         WHERE lower(project_id)=lower(OLD.project_id); END`,
];

// Triggers on the owner's own meeting tables, created only where those tables exist.
export const SHARED_MEETINGS_MEETING_TRIGGERS = [
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_meeting_deleted AFTER UPDATE OF deleted ON account_meetings
     WHEN NEW.deleted<>0
     BEGIN ${gone("owner_user_id=NEW.user_id AND meeting_id=lower(NEW.id)")} END`,
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_meeting_gone AFTER DELETE ON account_meetings
     BEGIN ${gone("owner_user_id=OLD.user_id AND meeting_id=lower(OLD.id)")} END`,
  // Unassigned, or assigned to another project: the record of the project it left goes.
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_unassigned AFTER DELETE ON account_meeting_projects
     BEGIN ${gone(`${sameMeeting("OLD")} AND lower(project_id)=lower(OLD.project_id)`)} END`,
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_reassigned AFTER UPDATE ON account_meeting_projects
     BEGIN ${gone(`${sameMeeting("NEW")} AND lower(project_id)<>lower(NEW.project_id)`)} END`,
  `CREATE TRIGGER IF NOT EXISTS imba_shared_meetings_assigned AFTER INSERT ON account_meeting_projects
     BEGIN ${gone(`${sameMeeting("NEW")} AND lower(project_id)<>lower(NEW.project_id)`)} END`,
];
