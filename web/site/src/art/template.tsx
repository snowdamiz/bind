import type { JSX } from "@solidjs/web";
import { isField, type CallSite, type Field } from "../sample.ts";
import art from "../sections/art.module.css";

export const listText = (items: readonly string[]) => new Intl.ListFormat("en-GB").format(items);

export const holeText = (field: Field) => "${" + field.expr + "}";

const FN = "log.info";

// The text before the first segment, for code that lines up with a character column.
export const CALL_OPEN = FN + "`";

export function Template<N extends string>(props: { statement: CallSite<N>; hole: (field: Field<N>) => JSX.Element }) {
  return <>{props.statement.segments.map((s) => (isField(s) ? props.hole(s) : s))}</>;
}

// The logging call as the source has it, without the statement's semicolon, which the code mocks add.
// Every code mock and every description of one renders through here.
export function Call<N extends string>(props: { statement: CallSite<N>; hole?: (field: Field<N>) => JSX.Element; fn?: string | undefined }) {
  return (
    <>
      <span class={props.fn}>{FN}</span>`
      <Template statement={props.statement} hole={props.hole ?? holeText} />`
    </>
  );
}

export function Slot(props: { field: Field; children: JSX.Element }) {
  return <span class={[art.slot, art[props.field.tone]]}>{props.children}</span>;
}

// A field's place in a shape, braced so a name never reads as a word of the line beside it.
export function ShapeSlot(props: { field: Field }) {
  return <Slot field={props.field}>{`{${props.field.name}}`}</Slot>;
}
