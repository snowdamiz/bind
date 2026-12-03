import github from "simple-icons/icons/github.svg?raw";
import art from "../sections/art.module.css";

// The only brand mark on the site. GitHub permits its logo to say a product integrates with GitHub,
// in black or white and unchanged; every other integration is named in text (site/CREDITS.md).
const MARKS = { github: github.replace(/<title>.*?<\/title>/, "") };

export function Mark(props: { name: keyof typeof MARKS; class: string | undefined }) {
  return <span class={[art.mark, props.class]} data-mark={props.name} innerHTML={MARKS[props.name]} />;
}
