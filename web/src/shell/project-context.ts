import { createContext, type Accessor } from "solid-js";
import type { Project } from "../api/session.ts";

export const ProjectContext = createContext<Accessor<Project>>();
