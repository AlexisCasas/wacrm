// @vitest-environment jsdom
import { cleanup, render } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { KeepListPosition } from "./keep-list-position";

const ROW = 50;

// jsdom has no layout: place each row by its DOM index minus the scroll offset.
beforeEach(() => {
  vi.spyOn(Element.prototype, "getBoundingClientRect").mockImplementation(function (this: Element) {
    const viewport = this.closest<HTMLElement>('[data-slot="scroll-area-viewport"]')!;
    if (this === viewport) return { top: 0, bottom: 200 } as DOMRect;
    const index = Array.from(this.parentElement!.children).indexOf(this);
    const top = index * ROW - viewport.scrollTop;
    return { top, bottom: top + ROW } as DOMRect;
  });
});
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

function setup(activeId: string, scrollTop: number) {
  const ids = Array.from({ length: 20 }, (_, i) => String(i + 1));
  const tree = (list: string[]) => (
    <div data-slot="scroll-area-viewport">
      <KeepListPosition activeId={activeId} ids={list}>
        {list.map((id) => <button key={id} data-conversation-id={id}>{id}</button>)}
      </KeepListPosition>
    </div>
  );
  const view = render(tree(ids));
  const viewport = view.container.firstElementChild as HTMLElement;
  viewport.scrollTop = scrollTop;
  return { ids, viewport, update: (list: string[]) => view.rerender(tree(list)) };
}

const toTop = (ids: string[], id: string) => [id, ...ids.filter((x) => x !== id)];

describe("KeepListPosition", () => {
  it("keeps the first visible row in place when the open chat jumps to the top", () => {
    const { ids, viewport, update } = setup("12", 9 * ROW); // rows 10-13 visible
    update(toTop(ids, "12"));
    expect(viewport.scrollTop).toBe(10 * ROW); // row 10 stays at the top edge
  });

  it("does not accumulate drift over several sends", () => {
    const { ids, viewport, update } = setup("12", 9 * ROW);
    const next = toTop(ids, "12");
    update(next);
    update([...next]); // same order again: nothing to correct
    expect(viewport.scrollTop).toBe(10 * ROW);
  });

  it("stays at the top when the user is at the top", () => {
    const { ids, viewport, update } = setup("3", 0);
    update(toTop(ids, "3"));
    expect(viewport.scrollTop).toBe(0);
  });

  it("leaves other chats moving alone", () => {
    const { ids, viewport, update } = setup("12", 9 * ROW);
    update(toTop(ids, "18"));
    expect(viewport.scrollTop).toBe(9 * ROW);
  });

  it("ignores index shifts caused by filtering", () => {
    const { ids, viewport, update } = setup("12", 9 * ROW);
    update(ids.filter((id) => Number(id) % 2 === 0));
    expect(viewport.scrollTop).toBe(9 * ROW);
  });
});
