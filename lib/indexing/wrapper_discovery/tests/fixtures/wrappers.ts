import { emit } from "telemetry";

export function inner(message: string, level: number, fields: object) {
  emit(level, `[inner] ${message}`, fields);
}

export function outer(message: string, fields: object, level: number) {
  inner(`outer ${message}!`, level, fields);
}
