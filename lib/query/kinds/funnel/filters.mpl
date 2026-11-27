from Kinds.Breakdown.Compiler import (
  BreakdownColumn, BreakdownComparison, BreakdownFilter, BreakdownPredicate, compile_event_filters
)
from QueryRelation import QueryParameter, ReadFieldType, ResolvedReadField

fn validate_filter(filter :: BreakdownFilter,
  fields :: List<ResolvedReadField>,
  step_event :: Option<U64>) -> Unit!String do
  case filter.column do
    BreakdownColumn.EventId -> Err("event IDs are set by the authorized funnel source and steps")
    BreakdownColumn.TemplateId -> Err("template IDs are not funnel filter fields")
    BreakdownColumn.RegistryField(id) ->
      let field = case List.find(fields, fn field -> field.field_id == id end) do
        None -> return Err("funnel filter requires an authorized registry field")
        Some(resolved) -> resolved
      end
      case step_event do
        Some(event_id) when event_id != field.event_id ->
          return Err("funnel step filter field belongs to a different event")
        _ -> ()
      end
      case (field.field_type, filter.predicate) do
        (kind, BreakdownPredicate.Compare(op, _)) ->
          let ordered = case op do
            BreakdownComparison.Eq -> false
            BreakdownComparison.Ne -> false
            _ -> true
          end
          case kind do
            ReadFieldType.BoolField when ordered -> Err("funnel comparison requires an ordered field")
            ReadFieldType.JsonField when ordered -> Err("funnel comparison requires an ordered field")
            _ -> Ok(())
          end
        (_, BreakdownPredicate.Contains(text)) when text == "" ->
          Err("funnel registry contains filter requires nonempty text")
        _ -> Ok(())
      end
    _ -> Ok(())
  end
end

pub fn compile_funnel_filters(filters :: List<BreakdownFilter>,
  fields :: List<ResolvedReadField>,
  step_event :: Option<U64>,
  prefix :: String) -> (String, List<QueryParameter>)!String do
  for filter in filters do
    validate_filter(filter, fields, step_event)?
  end
  # JSON fields project stored text. Only the operand renderer needs that view.
  let operands = for field in fields do
    case field.field_type do
      ReadFieldType.JsonField -> %{field | field_type: ReadFieldType.TextField}
      _ -> field
    end
  end
  let (clause, parameters) = compile_event_filters(filters, operands, prefix)?
  let predicate = if clause == "" do
    ""
  else
    String.slice(clause, String.length("WHERE "), String.length(clause))
  end
  Ok((predicate, parameters))
end
