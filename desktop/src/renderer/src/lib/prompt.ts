export const promptSections = ['Context', 'Task', 'Requirements', 'Constraints', 'Output']

export function composePrompt(blocks: Record<string, string>): string {
  return promptSections.flatMap(name => {
    const body = blocks[name]?.trim()
    return body ? [name + '\n' + body] : []
  }).join('\n\n')
}
