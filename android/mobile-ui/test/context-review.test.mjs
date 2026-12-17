import assert from "node:assert/strict";
import test from "node:test";
import { buildCorrectionPayload, buildPostMeetingRecommendationState } from "../src/context-review.mjs";
import { confirmContextSegment, contextRecommendationFor, data, nativeResult } from "../src/model.mjs";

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

test("confirmContextSegment dispatches only confirmContextSegment and updates segment state only after nativeResult", () => {
  const sent = [];
  globalThis.HallENative = { dispatch: (action, raw) => sent.push([action, JSON.parse(raw)]) };
  try {
    data.hallEAccount = { signedIn: true, needsSignIn: false, scope: "test-owner" };
    data.recordProjects = { signedIn: true, selected: "imba", rows: [{ id: "imba", name: "Imba" }, { id: "southwest-ai", name: "Southwest AI" }] };
    const meeting = {
      id: "m-phone-1",
      accountProject: "imba",
      contextSegments: [
        { id: "s2", segment_kind: "project_topic", project_id: "southwest-ai", initiative_tag: "hack", routing_status: "needs_review", confidence: 0.81, title: "Demo hackathon" },
      ],
    };
    data.meetings = [meeting];
    const rec = contextRecommendationFor(meeting);
    assert.ok(rec && rec.needsConfirmation);
    confirmContextSegment(meeting, rec.pendingItems[0], "southwest-ai");
    assert.deepEqual(sent, [
      ["confirmContextSegment", {
        meetingId: "m-phone-1",
        segmentIds: ["s2"],
        targetProjectId: "southwest-ai",
        initiativeTag: "hack",
        matchPhrases: ["Demo hackathon"],
        notes: "",
      }],
    ]);
    // Must NOT mutate segment or reassign whole recording before native confirms.
    assert.equal(meeting.accountProject, "imba");
    assert.equal(meeting.contextSegments[0].routing_status, "needs_review");

    nativeResult({
      contextSegmentConfirmed: {
        rawMeetingId: "m-phone-1",
        meetingId: "m-phone-1",
        targetProjectId: "southwest-ai",
        segmentIds: ["s2"],
      },
    });
    assert.equal(meeting.accountProject, "imba");
    assert.equal(meeting.contextSegments[0].routing_status, "user_confirmed");
    assert.equal(contextRecommendationFor(meeting), null);
  } finally {
    data.meetings = [];
    delete globalThis.HallENative;
  }
});
