<?php
error_reporting(E_ALL);
ini_set('display_errors', true);


$next_song = file('NextSong.txt');
$next_song = utf8_encode($next_song[0]);
$current_song = file('CurrentSong.txt');
$current_song = utf8_encode($current_song[0]);
$previous_songs = file('PreviousSongs.txt');

if (!isset($previous_songs[0]) || $previous_songs[0] != $current_song) {
	array_unshift($previous_songs, $current_song);
}

if (count($previous_songs) >= 13) {
	array_pop($previous_songs);
}

$file = fopen('PreviousSongs.txt', 'w');
foreach($previous_songs as $song) {
	fwrite($file, $song);
}
fclose($file);

// don't display the current song in the previous list on screen but do save it in the file
array_shift($previous_songs);

?>

<html>
	<head>
		<meta http-equiv="Refresh" content="15"/>
		<title>Realtime Playlist Generator</title>
		<style>TD { font-family: tahoma; font-size: 10px; }body,td,th {color: #000000;} body {background-color: #FFFFCC;} </style>
	</head>
	<body>
		<table>
			<tr>
				<td>Coming up next:</td>
				<td>&nbsp;</td>
				<td>
					<?php echo $next_song; ?>
				</td>
			</tr>
			<tr>
				<td colspan='3'><hr></td>
			</tr>
			<tr>
				<td>Now ON AIR:</td>
				<td>&nbsp;</td>
				<td>
					<b>
					<?php echo $current_song; ?>
					</b>
				</td>
			</tr>
			<tr>
				<td colspan='3'><hr></td>
			</tr>
			<tr>
				<td style="vertical-align: top">Previously played:</td>
				<td>&nbsp;</td>
				<td>
					<?php
						foreach($previous_songs as $song) {
							echo $song.'<br/><br/>';
						}
					?>
				</td>
				<tr>
					<td colspan='3'><hr></td>
				</tr>
			</tr>
		</table>
	</body>
</html>
