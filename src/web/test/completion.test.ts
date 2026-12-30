import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import type { AttachmentProvider, CompleteItem } from "$protocol";
import {
  CompletionController,
  applyAnnotationEdit,
  cloneDraftSnapshot,
  restoreAnnotations,
} from "../src/footer/completion.ts";
import { utf16ToUtf8 } from "../src/footer/paste.ts";

interface TriggerCase {
  name: string;
  text: string;
  cursor_utf8: number;
  expect_active: boolean;
  expect_provider?: string;
  expect_query?: string;
  expect_range?: { start: number; end: number };
  expect_request?: boolean;
  expect_local_label?: string;
  reply?: { items: CompleteItem[]; separators?: string[]; incomplete?: boolean };
  expect_selected?: number;
  action?: "accept" | "dismiss";
  expect_annotation?: { range: { start: number; end: number }; provider: string; value: string } | null;
  expect_navigated?: boolean;
  expect_next_query?: string;
  expect_next_base?: string;
  skip_accept?: boolean;
}

interface EditCase {
  name: string;
  prev: string;
  next: string;
  annotations: Array<{ range: { start: number; end: number }; provider: string; value: string }>;
  expect: Array<{ range: { start: number; end: number }; provider: string; value: string }>;
}

const cases = JSON.parse(
  readFileSync(new URL("../../../test/prompt_completion_cases.json", import.meta.url), "utf8"),
) as {
  debounce_ms: number;
  providers: AttachmentProvider[];
  trigger_cases: TriggerCase[];
  edit_cases: EditCase[];
};

test("web completion controller passes all shared prompt_completion_cases.json cases", () => {
  for (const tc of cases.trigger_cases) {
    const ctrl = new CompletionController();
    ctrl.setAgent("a");
    const req = ctrl.onTextChanged(tc.text, tc.cursor_utf8, cases.providers, 0);
    if (!tc.expect_active) {
      assert.equal(ctrl.session, null, tc.name);
      continue;
    }
    assert.ok(ctrl.session, tc.name);
    assert.equal(ctrl.session.provider, tc.expect_provider, tc.name);
    assert.equal(ctrl.session.query, tc.expect_query, tc.name);
    assert.deepEqual(ctrl.session.range, tc.expect_range, tc.name);
    assert.equal(req !== null, Boolean(tc.expect_request), tc.name);
    if (tc.expect_local_label) {
      assert.equal(ctrl.session.items[0].label, tc.expect_local_label, tc.name);
    }
    if (tc.reply) {
      assert.ok(req, tc.name);
      assert.equal(
        ctrl.onReply(req.requestId, req.agentId, req.providersEpoch, req.base, {
          items: tc.reply.items,
          separators: tc.reply.separators ?? [],
          incomplete: tc.reply.incomplete ?? false,
        }),
        true,
        tc.name,
      );
    }
    if (tc.expect_selected !== undefined) {
      assert.equal(ctrl.session.selected, tc.expect_selected, tc.name);
    }
    if (tc.skip_accept || !tc.action) continue;
    if (tc.action === "dismiss") {
      ctrl.dismiss();
      assert.equal(ctrl.session, null, tc.name);
      continue;
    }
    const outcome = ctrl.accept();
    if (tc.expect_navigated) {
      assert.equal(outcome.kind, "navigate", tc.name);
      assert.deepEqual(outcome.range, tc.expect_range, tc.name);
      assert.equal(outcome.request?.query, tc.expect_next_query, tc.name);
      assert.equal(outcome.request?.base, tc.expect_next_base, tc.name);
    } else {
      assert.equal(outcome.kind, "commit", tc.name);
      if (tc.expect_annotation) {
        assert.ok(outcome.annotation, tc.name);
        assert.deepEqual(outcome.annotation.range, tc.expect_annotation.range, tc.name);
        assert.equal(outcome.annotation.provider, tc.expect_annotation.provider, tc.name);
        assert.equal(outcome.annotation.value, tc.expect_annotation.value, tc.name);
      } else {
        assert.equal(outcome.annotation, null, tc.name);
      }
    }
  }

  for (const ec of cases.edit_cases) {
    const start = ec.annotations.map((ann) => ({ ...ann, available: true }));
    const got = applyAnnotationEdit(ec.prev, ec.next, start);
    assert.equal(got.length, ec.expect.length, ec.name);
    for (let i = 0; i < ec.expect.length; i++) {
      assert.deepEqual(got[i].range, ec.expect[i].range, ec.name);
      assert.equal(got[i].provider, ec.expect[i].provider, ec.name);
      assert.equal(got[i].value, ec.expect[i].value, ec.name);
    }
  }
});

test("web completion controller debounces incomplete lists, rejects stale replies, and tracks snapshots", () => {
  const providers: AttachmentProvider[] = [
    { name: "file", prefix: "@", description: "Files", icon: "file", can_complete: true, can_resolve: true },
  ];
  const ctrlA = new CompletionController();
  const ctrlB = new CompletionController();
  ctrlA.setAgent("a");
  ctrlB.setAgent("b");

  const r1 = ctrlA.onTextChanged("@f", 2, providers, 0);
  assert.ok(r1);
  assert.equal(ctrlB.session, null);
  assert.equal(
    ctrlA.onReply(r1.requestId, r1.agentId, r1.providersEpoch, r1.base, {
      items: [{ value: "f1", label: null, description: null, icon: null }],
      separators: ["/"],
      incomplete: true,
    }),
    true,
  );
  assert.equal(ctrlA.onTextChanged("@fi", 3, providers, 10), null);
  assert.equal(ctrlA.tick(129), null);
  const r2 = ctrlA.tick(130);
  assert.ok(r2);
  assert.equal(r2.query, "fi");
  assert.equal(ctrlA.onTextChanged("@fil", 4, providers, 140), null);
  assert.equal(ctrlA.onReply(r2.requestId, r2.agentId, r2.providersEpoch, r2.base, {
    items: [{ value: "file", label: null, description: null, icon: null }],
    separators: ["/"],
    incomplete: false,
  }), false);
  assert.equal(ctrlA.accept().kind, "none");
  assert.equal(ctrlA.tick(260)?.query, "fil");
  assert.equal(
    ctrlA.onReply(r1.requestId, r1.agentId, r1.providersEpoch, r1.base, {
      items: [{ value: "old", label: null, description: null, icon: null }],
      separators: [],
      incomplete: false,
    }),
    false,
  );

  const emojiText = "🚀 e\u0301 @a.zig";
  assert.equal(utf16ToUtf8(emojiText, 2), 4);
  const restored = restoreAnnotations(
    "@./a.zig @a.zig",
    [
      { range: { start: 0, end: 8 }, kind: { reference: { provider: "file", value: "./a.zig" } } },
      { range: { start: 9, end: 15 }, kind: { reference: { provider: "file", value: "a.zig" } } },
    ],
    providers,
  );
  assert.equal(restored.length, 2);
  assert.equal(restored[0].value, "./a.zig");
  assert.equal(restored[1].value, "a.zig");

  const snap = cloneDraftSnapshot("@./a.zig @a.zig", restored);
  const cleared = ctrlA.syncProviders([], restored);
  assert.equal(cleared[0].available, false);
  assert.equal(snap.annotations[0].available, true);
  assert.equal(
    ctrlA.onReply(r2.requestId, r2.agentId, r2.providersEpoch, r2.base, {
      items: [{ value: "stale", label: null, description: null, icon: null }],
      separators: [],
      incomplete: false,
    }),
    false,
  );
});

test("web completion controller fuzzy-matches components, guards loading, and handles Unicode spaces", () => {
  const providers: AttachmentProvider[] = [
    { name: "file", prefix: "@", description: "Files", icon: "file", can_complete: true, can_resolve: true },
  ];
  const ctrl = new CompletionController();
  ctrl.setAgent("a");

  const r1 = ctrl.onTextChangedUtf16("🚀 @src/", 8, providers, 0);
  assert.ok(r1);
  assert.equal(ctrl.session?.loading, true);
  assert.deepEqual(ctrl.accept(), { kind: "none" });
  assert.ok(ctrl.session);

  assert.equal(
    ctrl.onReply(r1.requestId, r1.agentId, r1.providersEpoch, r1.base, {
      items: [
        { value: "src/completion.ts", label: null, description: null, icon: null },
        { value: "src/editor.ts", label: null, description: null, icon: null },
        { value: "src/my café file.txt", label: null, description: null, icon: null },
      ],
      separators: ["/"],
      incomplete: false,
    }),
    true,
  );
  assert.equal(ctrl.session?.loading, false);

  assert.equal(ctrl.onTextChangedUtf16("🚀 @src/edt", 11, providers, 10), null);
  assert.equal(ctrl.session?.filtered.length, 1);
  assert.equal(ctrl.session?.items[ctrl.session.filtered[0]].value, "src/editor.ts");

  assert.equal(ctrl.onTextChangedUtf16("🚀 @src/my ", 11, providers, 20), null);
  assert.ok(ctrl.session);
  assert.equal(ctrl.session.filtered.length, 1);
  assert.equal(ctrl.session.items[ctrl.session.filtered[0]].value, "src/my café file.txt");

  const accepted = ctrl.accept();
  assert.equal(accepted.kind, "commit");
  assert.equal(accepted.annotation?.value, "src/my café file.txt");
  assert.deepEqual(accepted.annotation?.range, { start: 5, end: 27 });

  assert.equal(ctrl.onTextChangedUtf16("🚀 @src/", 8, providers, 30)?.query, "src/");
  ctrl.onReply(2, "a", 0, "", {
    items: [{ value: "src/my file.txt", label: null, description: null, icon: null }],
    separators: ["/"],
    incomplete: false,
  });
  assert.equal(ctrl.onTextChangedUtf16("🚀 @src/nope ", 13, providers, 40), null);
  assert.equal(ctrl.session, null);
});

test("completion refetches when the first reply belongs to a different directory", () => {
  const ctrl = new CompletionController();
  const req = ctrl.onTextChanged("@", 1, cases.providers, 0)!;
  assert.equal(ctrl.onTextChanged("@src/", 5, cases.providers, 1), null);
  ctrl.onReply(req.requestId, req.agentId, req.providersEpoch, req.base, {
    items: [{ value: "src/", label: null, description: null, icon: null }],
    separators: ["/"],
    incomplete: false,
  });
  assert.equal(ctrl.session?.filtered.length, 0);
  assert.equal(ctrl.tick(200)?.query, "src/");
});
