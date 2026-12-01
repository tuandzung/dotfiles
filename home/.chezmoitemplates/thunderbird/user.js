{{/* Include all userscripts in order */}}
{{- $settings := glob (joinPath .chezmoi.sourceDir ".chezmoitemplates/thunderbird/prefs/*.js") }}
{{- /* Then the profile's own, from the prefs folder named like the profile */}}
{{- $profile := .chezmoi.sourceFile | dir | base }}
{{- $settings = concat $settings (glob (joinPath .chezmoi.sourceDir ".chezmoitemplates/thunderbird/prefs" $profile "*.js")) }}
{{- range ($settings) }}
{{- includeTemplate . $ }}
{{- end }}
