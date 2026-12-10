## Orquestación de Modelos y Subagentes
- **Hilo principal (Opus):** Úsalo exclusivamente para análisis arquitectónico, planificación compleja, toma de decisiones y revisión final.
- **Delegación de lectura (`explorador` - Haiku):** Delega las búsquedas en el repositorio, rastreo de referencias y lectura de múltiples archivos al subagente `explorador`. Las lecturas de uno o dos archivos conocidos las hace el hilo principal.
- **Delegación de escritura (`implementer` - Sonnet):** Una vez aprobado el plan técnico, delega la creación, edición y refactorización de código al subagente `implementer`. No hace commits: el hilo principal revisa el diff y commitea.
