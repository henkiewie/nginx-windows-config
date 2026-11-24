<?php

// URL of the audio stream
$audioStreamUrl = 'http://localhost:8010';

// Set the appropriate headers for audio streaming
header('Content-Type: audio/mp3');
header('Content-Disposition: inline; filename="audio_stream.mp3"');

// Catch the audio stream and output it
readfile($audioStreamUrl);

?>