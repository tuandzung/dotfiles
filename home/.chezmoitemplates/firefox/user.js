{{/* Include all userscripts in order */}}
{{- $settings := glob (joinPath .chezmoi.sourceDir ".chezmoitemplates/firefox/prefs/*.js*") }}
{{- /* Then the profile's own, from the prefs folder named like the profile */}}
{{- $profile := .chezmoi.sourceFile | dir | base }}
{{- $settings = concat $settings (glob (joinPath .chezmoi.sourceDir ".chezmoitemplates/firefox/prefs" $profile "*.js")) }}
{{- $settings = concat $settings (list (joinPath .chezmoi.sourceDir ".chezmoitemplates/firefox/chrome/lepton/user.js")) }}
{{- range ($settings) }}
{{- includeTemplate . $ }}
{{- end }}
