import assert from "node:assert/strict";
import test from "node:test";
import { buildCorrectionPayload, buildPostMeetingRecommendationState } from "../src/context-review.mjs";

test("buildPostMeetingRecommendationState filters banter and surfaces pending ad-hoc phone recommendations", () => {
  const state = buildPostMeetingRecommendationState({
    meetingId: "m-phone-1",
    projects: [
      { id: "southwest-ai", name: "Southwest AI" },
      { id: "imba", name: "Imba" },
    ],
    segments: [
      { id: "s0", segment_kind: "banter", routing_status: "dismissed", title: "Chistes" },
      { id: "s1", segment_kind: "project_topic", project_id: "imba", routing_status: "auto_assigned", confidence: 0.92, title: "Plan semanal Imba" },
      { id: "s2", segment_kind: "project_topic", project_id: null, suggested_new_project_name: "Autositu y Habu", initiative_tag: "hackathon-autositu-habu", routing_status: "needs_review", confidence: 0.76, title: "Demo hackathon" },
    ],
  });

  assert.equal(state.needsConfirmation, true);
  assert.deepEqual(state.autoAssignedProjects, ["Imba"]);
  assert.equal(state.pendingItems.length, 1);
  assert.equal(state.pendingItems[0].suggestedNewProjectName, "Autositu y Habu");
  assert.equal(state.pendingItems[0].initiativeTag, "hackathon-autositu-habu");
  assert.equal(state.pendingItems[0].confidencePercent, 76);

  const payload = buildCorrectionPayload({
    meetingId: "m-phone-1",
    segmentId: "s2",
    targetProjectId: "southwest-ai",
    initiativeTag: "hackathon-autositu-habu",
    matchPhrases: ["Autositu", "Habu"],
    notes: "Parte de la hackathon de Southwest AI",
  });
  assert.equal(payload.targetProjectId, "southwest-ai");
  assert.deepEqual(payload.segmentIds, ["s2"]);
  assert.deepEqual(payload.matchPhrases, ["Autositu", "Habu"]);
});
